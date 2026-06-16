// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title P2P Escrow for OTC token trading
/// @notice Seller locks tokens; funds release only after seller confirms fiat receipt.
///         Disputes are resolved by a trusted arbitrator (platform admin).
contract P2PEscrow is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ── Types ─────────────────────────────────────────────────────────────────

    enum OrderStatus {
        Open,       // waiting for buyer to take
        Locked,     // buyer took, waiting for fiat payment
        Paid,       // buyer marked paid, waiting for seller to confirm
        Released,   // done — tokens sent to buyer
        Cancelled,  // refunded to seller
        Disputed    // frozen, waiting for arbitrator
    }

    struct Order {
        address seller;
        address buyer;
        address token;
        uint256 amount;       // token units locked
        uint256 fiatAmount;   // expected fiat (informational, scaled ×100 for cents)
        string  fiatCurrency; // "CNY" | "USD" etc.
        string  payMethod;    // "支付宝" | "微信" | "银行卡"
        OrderStatus status;
        uint256 createdAt;
        uint256 lockedAt;
        uint256 paidAt;
        uint256 lockTimeout;  // buyer must mark paid within this many seconds
    }

    // ── Storage ───────────────────────────────────────────────────────────────

    mapping(uint256 => Order) public orders;
    uint256 public orderCount;

    address public arbitrator;
    uint256 public feeRate;       // basis points (30 = 0.3 %)
    address public feeRecipient;

    uint256 public constant MIN_LOCK_TIMEOUT     = 10 minutes;
    uint256 public constant MAX_LOCK_TIMEOUT     = 60 minutes;
    uint256 public constant CONFIRM_TIMEOUT      = 15 minutes; // seller must confirm after buyer marks paid

    // ── Events ────────────────────────────────────────────────────────────────

    event OrderCreated  (uint256 indexed orderId, address indexed seller, address token, uint256 amount);
    event OrderTaken    (uint256 indexed orderId, address indexed buyer);
    event PaymentMarked (uint256 indexed orderId, address indexed buyer);
    event OrderReleased (uint256 indexed orderId, address indexed buyer, uint256 fee);
    event OrderCancelled(uint256 indexed orderId, address indexed actor);
    event DisputeRaised (uint256 indexed orderId, address indexed raiser);
    event DisputeResolved(uint256 indexed orderId, bool buyerWins);

    // ── Constructor ───────────────────────────────────────────────────────────

    constructor(address _arbitrator, uint256 _feeRate, address _feeRecipient)
        Ownable(msg.sender)
    {
        require(_feeRate <= 100, "Fee > 1%");
        arbitrator   = _arbitrator;
        feeRate      = _feeRate;
        feeRecipient = _feeRecipient;
    }

    // ── Seller actions ────────────────────────────────────────────────────────

    /// @notice Create a new sell order and lock tokens into escrow.
    function createOrder(
        address token,
        uint256 amount,
        uint256 fiatAmount,
        string calldata fiatCurrency,
        string calldata payMethod,
        uint256 lockTimeout
    ) external nonReentrant returns (uint256 orderId) {
        require(amount > 0, "amount = 0");
        require(lockTimeout >= MIN_LOCK_TIMEOUT && lockTimeout <= MAX_LOCK_TIMEOUT, "bad timeout");

        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);

        orderId = ++orderCount;
        orders[orderId] = Order({
            seller:       msg.sender,
            buyer:        address(0),
            token:        token,
            amount:       amount,
            fiatAmount:   fiatAmount,
            fiatCurrency: fiatCurrency,
            payMethod:    payMethod,
            status:       OrderStatus.Open,
            createdAt:    block.timestamp,
            lockedAt:     0,
            paidAt:       0,
            lockTimeout:  lockTimeout
        });

        emit OrderCreated(orderId, msg.sender, token, amount);
    }

    /// @notice Seller cancels an open order and recovers tokens.
    function cancelOpenOrder(uint256 orderId) external nonReentrant {
        Order storage o = orders[orderId];
        require(o.seller == msg.sender, "not seller");
        require(o.status == OrderStatus.Open, "not open");

        o.status = OrderStatus.Cancelled;
        IERC20(o.token).safeTransfer(o.seller, o.amount);

        emit OrderCancelled(orderId, msg.sender);
    }

    /// @notice After buyer marks paid, seller confirms fiat received → releases tokens.
    function confirmRelease(uint256 orderId) external nonReentrant {
        Order storage o = orders[orderId];
        require(o.seller == msg.sender, "not seller");
        require(o.status == OrderStatus.Paid, "not paid");

        _release(orderId);
    }

    /// @notice Seller cancels a locked order after buyer's payment window expires.
    function cancelExpiredLock(uint256 orderId) external nonReentrant {
        Order storage o = orders[orderId];
        require(o.seller == msg.sender, "not seller");
        require(o.status == OrderStatus.Locked, "not locked");
        require(block.timestamp > o.lockedAt + o.lockTimeout, "not expired");

        o.status = OrderStatus.Cancelled;
        IERC20(o.token).safeTransfer(o.seller, o.amount);

        emit OrderCancelled(orderId, msg.sender);
    }

    // ── Buyer actions ─────────────────────────────────────────────────────────

    /// @notice Buyer reserves the order (locks it so no one else can take it).
    function takeOrder(uint256 orderId) external nonReentrant {
        Order storage o = orders[orderId];
        require(o.status == OrderStatus.Open, "not open");
        require(o.seller != msg.sender, "own order");

        o.buyer    = msg.sender;
        o.status   = OrderStatus.Locked;
        o.lockedAt = block.timestamp;

        emit OrderTaken(orderId, msg.sender);
    }

    /// @notice Buyer confirms they have sent fiat payment.
    function markPaid(uint256 orderId) external {
        Order storage o = orders[orderId];
        require(o.buyer == msg.sender, "not buyer");
        require(o.status == OrderStatus.Locked, "not locked");
        require(block.timestamp <= o.lockedAt + o.lockTimeout, "window expired");

        o.status = OrderStatus.Paid;
        o.paidAt = block.timestamp;

        emit PaymentMarked(orderId, msg.sender);
    }

    // ── Dispute ───────────────────────────────────────────────────────────────

    /// @notice Either party raises a dispute to freeze the order.
    /// Buyer can dispute when: order is Paid AND seller hasn't confirmed within CONFIRM_TIMEOUT.
    /// Seller can dispute when: order is Paid (e.g. fraud claim).
    function raiseDispute(uint256 orderId) external {
        Order storage o = orders[orderId];
        require(o.seller == msg.sender || o.buyer == msg.sender, "not participant");
        require(o.status == OrderStatus.Paid, "can only dispute Paid orders");

        // Buyer must wait for confirm window before disputing (gives seller time to confirm).
        if (o.buyer == msg.sender) {
            require(block.timestamp > o.paidAt + CONFIRM_TIMEOUT, "wait for seller to confirm");
        }

        o.status = OrderStatus.Disputed;
        emit DisputeRaised(orderId, msg.sender);
    }

    /// @notice Arbitrator resolves a disputed order.
    function resolveDispute(uint256 orderId, bool buyerWins) external nonReentrant {
        require(msg.sender == arbitrator, "not arbitrator");
        Order storage o = orders[orderId];
        require(o.status == OrderStatus.Disputed, "not disputed");

        if (buyerWins) {
            _release(orderId);
        } else {
            o.status = OrderStatus.Cancelled;
            IERC20(o.token).safeTransfer(o.seller, o.amount);
        }

        emit DisputeResolved(orderId, buyerWins);
    }

    // ── Internal ──────────────────────────────────────────────────────────────

    function _release(uint256 orderId) internal {
        Order storage o = orders[orderId];
        uint256 fee      = o.amount * feeRate / 10_000;
        uint256 toSend   = o.amount - fee;

        o.status = OrderStatus.Released;

        if (fee > 0) IERC20(o.token).safeTransfer(feeRecipient, fee);
        IERC20(o.token).safeTransfer(o.buyer, toSend);

        emit OrderReleased(orderId, o.buyer, fee);
    }

    // ── Owner config ──────────────────────────────────────────────────────────

    function setArbitrator(address _arbitrator) external onlyOwner {
        arbitrator = _arbitrator;
    }

    function setFeeRate(uint256 _feeRate) external onlyOwner {
        require(_feeRate <= 100, "Fee > 1%");
        feeRate = _feeRate;
    }

    function setFeeRecipient(address _feeRecipient) external onlyOwner {
        feeRecipient = _feeRecipient;
    }
}
