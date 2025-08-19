// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";

import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PoolManager} from "v4-core/PoolManager.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";

import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {PoolId} from "v4-core/types/PoolId.sol";

import {Hooks} from "v4-core/libraries/Hooks.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {SqrtPriceMath} from "v4-core/libraries/SqrtPriceMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

import {ERC1155TokenReceiver} from "solmate/src/tokens/ERC1155.sol";

import "forge-std/console.sol";
import {PointsHook} from "../src/PointsHook.sol";

contract TestPointsHook is Test, Deployers, ERC1155TokenReceiver {
    MockERC20 token;

    Currency ethCurrency = Currency.wrap(address(0));
    Currency tokenCurrency;

    PointsHook hook;

    // Test users
    address user1 = address(1);
    address user2 = address(2);
    address user3 = address(3);

    function setUp() public {
        // Step 1 + 2
        // Deploy PoolManager and Router contracts
        deployFreshManagerAndRouters();

        // Deploy our TOKEN contract
        token = new MockERC20("Test Token", "TEST", 18);
        tokenCurrency = Currency.wrap(address(token));

        // Mint a bunch of TOKEN to ourselves and test users
        token.mint(address(this), 1000 ether);
        token.mint(user1, 1000 ether);
        token.mint(user2, 1000 ether);
        token.mint(user3, 1000 ether);

        // Deploy hook to an address that has the proper flags set
        uint160 flags = uint160(Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG);
        deployCodeTo("PointsHook.sol", abi.encode(manager), address(flags));

        // Deploy our hook
        hook = PointsHook(address(flags));

        // Approve our TOKEN for spending on the swap router and modify liquidity router
        token.approve(address(swapRouter), type(uint256).max);
        token.approve(address(modifyLiquidityRouter), type(uint256).max);

        // Approve for test users
        vm.startPrank(user1);
        token.approve(address(swapRouter), type(uint256).max);
        token.approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(user2);
        token.approve(address(swapRouter), type(uint256).max);
        token.approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(user3);
        token.approve(address(swapRouter), type(uint256).max);
        token.approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();

        // Initialize a pool
        (key, ) = initPool(
            ethCurrency, // Currency 0 = ETH
            tokenCurrency, // Currency 1 = TOKEN
            hook, // Hook Contract
            3000, // Swap Fees
            SQRT_PRICE_1_1 // Initial Sqrt(P) value = 1
        );

        // Add more liquidity to the pool to handle larger swaps
        uint160 sqrtPriceAtTickLower = TickMath.getSqrtPriceAtTick(-60);
        uint160 sqrtPriceAtTickUpper = TickMath.getSqrtPriceAtTick(60);

        uint256 ethToAdd = 10 ether; // Increased from 0.1 ether
        uint128 liquidityDelta = LiquidityAmounts.getLiquidityForAmount0(
            SQRT_PRICE_1_1,
            sqrtPriceAtTickUpper,
            ethToAdd
        );

        modifyLiquidityRouter.modifyLiquidity{value: ethToAdd}(
            key,
            ModifyLiquidityParams({
                tickLower: -60,
                tickUpper: 60,
                liquidityDelta: int256(uint256(liquidityDelta)),
                salt: bytes32(0)
            }),
            ZERO_BYTES
        );

        // Fund test users with ETH
        vm.deal(user1, 100 ether);
        vm.deal(user2, 100 ether);
        vm.deal(user3, 100 ether);
    }

    // Test basic swap functionality
    function test_swap_basic() public {
        uint256 poolIdUint = uint256(PoolId.unwrap(key.toId()));
        uint256 pointsBalanceOriginal = hook.balanceOf(address(this), poolIdUint);

        // Set user address in hook data
        bytes memory hookData = abi.encode(address(this));

        // Swap 0.001 ether for tokens
        // Should get 20% of 0.001 * 10**18 points = 2 * 10**14
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            hookData
        );

        uint256 pointsBalanceAfterSwap = hook.balanceOf(address(this), poolIdUint);
        assertEq(pointsBalanceAfterSwap - pointsBalanceOriginal, 2 * 10 ** 14);
    }

    // Test first-time user gets base multiplier (100%) + VIP bonus
    function test_first_time_user_multiplier() public {
        uint256 poolIdUint = uint256(PoolId.unwrap(key.toId()));
        bytes memory hookData = abi.encode(user1);

        vm.startPrank(user1);
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            hookData
        );
        vm.stopPrank();

        // Check user stats
        (uint256 totalPoints, uint256 streak, , uint256 multiplier, ) = hook.getUserStats(user1);
        
        assertEq(streak, 1, "First activity should set streak to 1");
        assertEq(multiplier, 105, "First-time user should have base multiplier (100%) + Bronze bonus (5%)");
        assertEq(totalPoints, 2 * 10 ** 14 * 105 / 100, "Should receive points with Bronze multiplier");
        assertEq(hook.balanceOf(user1, poolIdUint), 2 * 10 ** 14 * 105 / 100, "ERC1155 balance should match");
    }

    // Test consecutive day streak bonuses
    function test_consecutive_days_streak() public {
        uint256 poolIdUint = uint256(PoolId.unwrap(key.toId()));
        bytes memory hookData = abi.encode(user1);

        // Day 1
        vm.startPrank(user1);
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            hookData
        );
        vm.stopPrank();

        // Advance to next day
        vm.warp(block.timestamp + 1 days);

        // Day 2
        vm.startPrank(user1);
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            hookData
        );
        vm.stopPrank();

        (uint256 totalPoints, uint256 streak, , uint256 multiplier, ) = hook.getUserStats(user1);
        
        assertEq(streak, 2, "Should have 2-day streak");
        assertEq(multiplier, 115, "Day 2 should have 115% multiplier (base 100% + 10% streak + 5% Bronze)");
        
        // First swap: 2 * 10**14 * 105 / 100 points (base + Bronze)
        // Second swap: 2 * 10**14 * 115 / 100 points (base + streak + Bronze)
        uint256 expectedTotal = (2 * 10**14 * 105 / 100) + (2 * 10**14 * 115 / 100);
        assertEq(totalPoints, expectedTotal, "Total points should include streak and Bronze bonus");
    }

    // Test streak reset after missing days
    function test_streak_reset() public {
        bytes memory hookData = abi.encode(user1);

        // Day 1
        vm.startPrank(user1);
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            hookData
        );
        vm.stopPrank();

        // Advance 3 days (should reset streak)
        vm.warp(block.timestamp + 3 days);

        // Activity after 3 days
        vm.startPrank(user1);
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            hookData
        );
        vm.stopPrank();

        (, uint256 streak, , uint256 multiplier, ) = hook.getUserStats(user1);
        
        assertEq(streak, 1, "Streak should reset to 1 after 3+ days gap");
        assertEq(multiplier, 105, "Multiplier should reset to base (100%) + Bronze (5%)");
    }

    // Test VIP tier progression
    function test_vip_tier_progression() public {
        bytes memory hookData = abi.encode(user1);

        // Initially no tier
        assertEq(uint256(hook.getUserTier(user1)), 0, "Should start with no VIP tier");

        // Make enough swaps to reach Bronze (1000 points)
        // Each 0.001 ether swap gives 0.001 * 10**18 / 5 * 105/100 = 2.1 * 10**14 points
        // Need ~5 swaps to reach 1000 points
        vm.startPrank(user1);
        for (uint i = 0; i < 5; i++) {
            swapRouter.swap{value: 0.001 ether}(
                key,
                SwapParams({
                    zeroForOne: true,
                    amountSpecified: -0.001 ether,
                    sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                }),
                PoolSwapTest.TestSettings({
                    takeClaims: false,
                    settleUsingBurn: false
                }),
                hookData
            );
        }
        vm.stopPrank();

        // Check if reached Bronze tier
        (uint256 totalPoints, , , , ) = hook.getUserStats(user1);
        assertGe(totalPoints, 1000, "Should have enough points for Bronze tier");
        assertEq(uint256(hook.getUserTier(user1)), 1, "Should reach Bronze tier");
        assertEq(hook.getUserMultiplier(user1), 105, "Bronze tier should add 5% bonus");
    }

    // Test liquidity provision rewards
    function test_add_liquidity_rewards() public {
        uint256 poolIdUint = uint256(PoolId.unwrap(key.toId()));
        bytes memory hookData = abi.encode(user1);

        uint256 initialBalance = hook.balanceOf(user1, poolIdUint);

        // Add liquidity
        uint256 ethToAdd = 0.01 ether;
        uint160 sqrtPriceAtTickUpper = TickMath.getSqrtPriceAtTick(60);
        uint128 liquidityDelta = LiquidityAmounts.getLiquidityForAmount0(
            SQRT_PRICE_1_1,
            sqrtPriceAtTickUpper,
            ethToAdd
        );
        uint256 tokenToAdd = LiquidityAmounts.getAmount1ForLiquidity(
            TickMath.getSqrtPriceAtTick(-60),
            SQRT_PRICE_1_1,
            liquidityDelta
        );

        vm.startPrank(user1);
        modifyLiquidityRouter.modifyLiquidity{value: ethToAdd}(
            key,
            ModifyLiquidityParams({
                tickLower: -60,
                tickUpper: 60,
                liquidityDelta: int256(uint256(liquidityDelta)),
                salt: bytes32(0)
            }),
            hookData
        );
        vm.stopPrank();

        uint256 finalBalance = hook.balanceOf(user1, poolIdUint);
        uint256 pointsEarned = finalBalance - initialBalance;

        // Should get 10% of tokens added as points, allow for rounding
        uint256 expectedPoints = tokenToAdd / 10;
        assertApproxEqAbs(pointsEarned, expectedPoints, 1, "Should receive 10% of tokens added as points");
    }

    // Test maximum streak multiplier cap
    function test_max_streak_multiplier() public {
        bytes memory hookData = abi.encode(user1);

        // Simulate 50 consecutive days
        vm.startPrank(user1);
        for (uint i = 0; i < 50; i++) {
            swapRouter.swap{value: 0.001 ether}(
                key,
                SwapParams({
                    zeroForOne: true,
                    amountSpecified: -0.001 ether,
                    sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                }),
                PoolSwapTest.TestSettings({
                    takeClaims: false,
                    settleUsingBurn: false
                }),
                hookData
            );
            
            // Advance to next day
            vm.warp(block.timestamp + 1 days);
        }
        vm.stopPrank();

        (, uint256 streak, , uint256 multiplier, ) = hook.getUserStats(user1);
        
        assertEq(streak, 50, "Should have 50-day streak");
        assertEq(multiplier, 505, "Should be capped at maximum multiplier (500% + 5% Bronze)");
    }

    // Test same-day activities don't increase streak
    function test_same_day_no_streak_increase() public {
        bytes memory hookData = abi.encode(user1);

        // First activity of the day
        vm.startPrank(user1);
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            hookData
        );

        // Second activity same day (advance 1 hour)
        vm.warp(block.timestamp + 1 hours);
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            hookData
        );
        vm.stopPrank();

        (, uint256 streak, , , ) = hook.getUserStats(user1);
        assertEq(streak, 1, "Same-day activities should not increase streak");
    }

    // Test events are emitted correctly
    function test_events_emission() public {
        bytes memory hookData = abi.encode(user1);

        // Expect PointsAwarded event with Bronze multiplier
        vm.expectEmit(true, false, false, true);
        emit PointsAwarded(user1, uint256(PoolId.unwrap(key.toId())), 2 * 10**14, 2 * 10**14 * 105 / 100, 105);

        // Expect StreakUpdated event  
        vm.expectEmit(true, false, false, true);
        emit StreakUpdated(user1, 1);

        vm.startPrank(user1);
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            hookData
        );
        vm.stopPrank();
    }

    // Test no rewards without hook data
    function test_no_rewards_without_hook_data() public {
        uint256 poolIdUint = uint256(PoolId.unwrap(key.toId()));
        uint256 initialBalance = hook.balanceOf(address(this), poolIdUint);

        // Swap without hook data
        swapRouter.swap{value: 0.001 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.001 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            "" // Empty hook data
        );

        uint256 finalBalance = hook.balanceOf(address(this), poolIdUint);
        assertEq(finalBalance, initialBalance, "Should not receive points without hook data");
    }

    // Custom events for testing
    event PointsAwarded(address indexed user, uint256 poolId, uint256 basePoints, uint256 finalPoints, uint256 multiplier);
    event StreakUpdated(address indexed user, uint256 consecutiveDays);
    event TierUpgrade(address indexed user, string tier);
}