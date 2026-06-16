// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/P2PEscrow.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockUSDT is ERC20 {
    constructor() ERC20("Tether USD", "USDT") {
        _mint(msg.sender, 1_000_000 * 1e6);
    }
    function decimals() public pure override returns (uint8) { return 6; }
}

contract P2PEscrowTest is Test {
    P2PEscrow escrow;
    MockUSDT  usdt;

    address owner        = makeAddr("owner");
    address arbitrator   = makeAddr("arbitrator");
    address seller       = makeAddr("seller");
    address buyer        = makeAddr("buyer");
    address feeRecipient = makeAddr("feeRecipient");

    uint256 constant AMOUNT      = 100 * 1e6; // 100 USDT
    uint256 constant FIAT_AMOUNT = 72000;      // 720.00 CNY (×100)
    uint256 constant LOCK_TIME   = 30 minutes;

    function setUp() public {
        vm.startPrank(owner);
        usdt   = new MockUSDT();
        escrow = new P2PEscrow(arbitrator, 30, feeRecipient); // 0.3% fee
        usdt.transfer(seller, 1_000 * 1e6);
        vm.stopPrank();
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    function _createOrder() internal returns (uint256 orderId) {
        vm.startPrank(seller);
        usdt.approve(address(escrow), AMOUNT);
        orderId = escrow.createOrder(address(usdt), AMOUNT, FIAT_AMOUNT, "CNY", unicode"支付宝", LOCK_TIME);
        vm.stopPrank();
    }

    function _createAndTake() internal returns (uint256 orderId) {
        orderId = _createOrder();
        vm.prank(buyer);
        escrow.takeOrder(orderId);
    }

    function _createTakeAndPay() internal returns (uint256 orderId) {
        orderId = _createAndTake();
        vm.prank(buyer);
        escrow.markPaid(orderId);
    }

    // ── Tests ─────────────────────────────────────────────────────────────────

    function test_CreateOrder_LocksTokens() public {
        uint256 before = usdt.balanceOf(address(escrow));
        _createOrder();
        assertEq(usdt.balanceOf(address(escrow)), before + AMOUNT);

        (address s,,,,,,,P2PEscrow.OrderStatus status,,,,) = escrow.orders(1);
        assertEq(s, seller);
        assertEq(uint8(status), uint8(P2PEscrow.OrderStatus.Open));
    }

    function test_HappyPath() public {
        uint256 orderId = _createTakeAndPay();

        uint256 buyerBefore = usdt.balanceOf(buyer);
        uint256 feeBefore   = usdt.balanceOf(feeRecipient);

        vm.prank(seller);
        escrow.confirmRelease(orderId);

        uint256 fee = AMOUNT * 30 / 10_000;
        assertEq(usdt.balanceOf(buyer),        buyerBefore + AMOUNT - fee);
        assertEq(usdt.balanceOf(feeRecipient), feeBefore + fee);
        assertEq(usdt.balanceOf(address(escrow)), 0);

        (,,,,,,, P2PEscrow.OrderStatus status,,,,) = escrow.orders(orderId);
        assertEq(uint8(status), uint8(P2PEscrow.OrderStatus.Released));
    }

    function test_CancelOpenOrder() public {
        uint256 orderId = _createOrder();
        uint256 sellerBefore = usdt.balanceOf(seller);

        vm.prank(seller);
        escrow.cancelOpenOrder(orderId);

        assertEq(usdt.balanceOf(seller), sellerBefore + AMOUNT);
        (,,,,,,, P2PEscrow.OrderStatus status,,,,) = escrow.orders(orderId);
        assertEq(uint8(status), uint8(P2PEscrow.OrderStatus.Cancelled));
    }

    function test_CancelExpiredLock() public {
        uint256 orderId = _createAndTake();

        vm.warp(block.timestamp + LOCK_TIME + 1);

        uint256 sellerBefore = usdt.balanceOf(seller);
        vm.prank(seller);
        escrow.cancelExpiredLock(orderId);

        assertEq(usdt.balanceOf(seller), sellerBefore + AMOUNT);
    }

    function test_CannotCancelLockBeforeExpiry() public {
        uint256 orderId = _createAndTake();

        vm.prank(seller);
        vm.expectRevert("not expired");
        escrow.cancelExpiredLock(orderId);
    }

    function test_MarkPaid_AfterWindowReverts() public {
        uint256 orderId = _createAndTake();

        vm.warp(block.timestamp + LOCK_TIME + 1);

        vm.prank(buyer);
        vm.expectRevert("window expired");
        escrow.markPaid(orderId);
    }

    function test_Dispute_BuyerWins() public {
        uint256 orderId = _createTakeAndPay();

        // Fast-forward past seller confirm window
        vm.warp(block.timestamp + escrow.CONFIRM_TIMEOUT() + 1);

        vm.prank(buyer);
        escrow.raiseDispute(orderId);

        uint256 buyerBefore = usdt.balanceOf(buyer);
        vm.prank(arbitrator);
        escrow.resolveDispute(orderId, true);

        uint256 fee = AMOUNT * 30 / 10_000;
        assertEq(usdt.balanceOf(buyer), buyerBefore + AMOUNT - fee);
    }

    function test_Dispute_SellerWins() public {
        uint256 orderId = _createTakeAndPay();

        // Seller raises dispute (fraud claim)
        vm.prank(seller);
        escrow.raiseDispute(orderId);

        uint256 sellerBefore = usdt.balanceOf(seller);
        vm.prank(arbitrator);
        escrow.resolveDispute(orderId, false);

        assertEq(usdt.balanceOf(seller), sellerBefore + AMOUNT);
    }

    function test_BuyerCannotDisputeBeforeConfirmWindow() public {
        uint256 orderId = _createTakeAndPay();

        vm.prank(buyer);
        vm.expectRevert("wait for seller to confirm");
        escrow.raiseDispute(orderId);
    }

    function test_NonArbitratorCannotResolve() public {
        uint256 orderId = _createTakeAndPay();
        vm.prank(seller);
        escrow.raiseDispute(orderId);

        vm.prank(seller);
        vm.expectRevert("not arbitrator");
        escrow.resolveDispute(orderId, true);
    }

    function test_SellerCannotTakeOwnOrder() public {
        uint256 orderId = _createOrder();

        vm.prank(seller);
        vm.expectRevert("own order");
        escrow.takeOrder(orderId);
    }

    function test_FeeRate_CannotExceed1Percent() public {
        vm.prank(owner);
        vm.expectRevert("Fee > 1%");
        escrow.setFeeRate(101);
    }
}
