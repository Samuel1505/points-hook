// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";
import {ERC1155} from "solmate/src/tokens/ERC1155.sol";

import {Currency} from "v4-core/types/Currency.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";

import {Hooks} from "v4-core/libraries/Hooks.sol";
import "forge-std/console.sol";

contract PointsHook is BaseHook, ERC1155 {
    // Multiplier system storage
    mapping(address => uint256) public userTotalPoints;
    mapping(address => uint256) public userLastActivity;
    mapping(address => uint256) public consecutiveDays;
    
    // Constants for multiplier system
    uint256 public constant SECONDS_IN_DAY = 86400;
    uint256 public constant MAX_STREAK_MULTIPLIER = 500; // 5x multiplier (500/100)
    uint256 public constant BASE_MULTIPLIER = 100; // 1x multiplier (100/100)
    
    // VIP tier thresholds
    uint256 public constant BRONZE_THRESHOLD = 1000;
    uint256 public constant SILVER_THRESHOLD = 5000;
    uint256 public constant GOLD_THRESHOLD = 25000;
    uint256 public constant DIAMOND_THRESHOLD = 100000;
    
    // Events
    event PointsAwarded(address indexed user, uint256 poolId, uint256 basePoints, uint256 finalPoints, uint256 multiplier);
    event StreakUpdated(address indexed user, uint256 consecutiveDays);
    event TierUpgrade(address indexed user, string tier);
    
    enum VIPTier { None, Bronze, Silver, Gold, Diamond }
    
    constructor(IPoolManager _manager) BaseHook(_manager) {}

    // Set up hook permissions to return `true`
    // for the two hook functions we are using
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterAddLiquidity: true, // Enable LP rewards
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // Implement the ERC1155 `uri` function
    function uri(uint256) public view virtual override returns (string memory) {
        return "https://api.example.com/token/{id}";
    }

    // Stub implementation of `afterSwap`
    function _afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata swapParams,
        BalanceDelta delta,
        bytes calldata hookData
    ) internal override returns (bytes4, int128) {
        // If this is not an ETH-TOKEN pool with this hook attached, ignore
        if (!key.currency0.isAddressZero()) return (this.afterSwap.selector, 0);

        // We only mint points if user is buying TOKEN with ETH
        if (!swapParams.zeroForOne) return (this.afterSwap.selector, 0);

        uint256 ethSpendAmount = uint256(int256(-delta.amount0()));
        uint256 basePoints = ethSpendAmount / 5; // Base 20% reward

        // Apply multipliers and mint the points
        _assignPointsWithMultiplier(key.toId(), hookData, basePoints, "SWAP");

        return (this.afterSwap.selector, 0);
    }

    function _afterAddLiquidity(
        address,
        PoolKey calldata key,
        ModifyLiquidityParams calldata,
        BalanceDelta delta,
        BalanceDelta feesAccrued,
        bytes calldata hookData
    ) internal override returns (bytes4, BalanceDelta) {
        // This check is a robust way to ensure we're in the expected pool type.
        if (key.currency1.isAddressZero()) {
            return (this.afterAddLiquidity.selector, BalanceDelta.wrap(0));
        }
        
        uint256 tokenAddedAmount = uint256(int256(-delta.amount1()));
        uint256 basePoints = tokenAddedAmount / 10; // Base 10% reward

        // Check if any token was actually added to avoid unnecessary minting
        if (basePoints > 0) {
            _assignPointsWithMultiplier(key.toId(), hookData, basePoints, "LIQUIDITY");
        }

        return (this.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    function _assignPointsWithMultiplier(
        PoolId poolId, 
        bytes calldata hookData, 
        uint256 basePoints, 
        string memory action
    ) internal {
        // If no hookData is passed in, no points will be assigned to anyone
        if (hookData.length == 0) return;

        // Extract user address from hookData
        address user = abi.decode(hookData, (address));

        // If there is hookData but not in the format we're expecting and user address is zero
        // nobody gets any points
        if (user == address(0)) return;

        // Update streak and get multiplier
        uint256 multiplier = _updateUserStreak(user);
        
        // Apply VIP tier bonus
        multiplier += _getVIPTierBonus(user);
        
        // Calculate final points
        uint256 finalPoints = (basePoints * multiplier) / 100;
        
        // Update user's total points
        userTotalPoints[user] += finalPoints;
        
        // Check for tier upgrade
        _checkTierUpgrade(user);
        
        // Mint points to the user
        uint256 poolIdUint = uint256(PoolId.unwrap(poolId));
        _mint(user, poolIdUint, finalPoints, "");
        
        emit PointsAwarded(user, poolIdUint, basePoints, finalPoints, multiplier);
    }
    
    function _updateUserStreak(address user) internal returns (uint256 multiplier) {
        uint256 currentTime = block.timestamp;
        uint256 lastActivity = userLastActivity[user];
        
        // If this is the user's first activity
        if (lastActivity == 0) {
            consecutiveDays[user] = 1;
            userLastActivity[user] = currentTime;
            emit StreakUpdated(user, 1);
            return BASE_MULTIPLIER;
        }
        
        uint256 timeDiff = currentTime - lastActivity;
        
        // If activity within the same day, keep current streak
        if (timeDiff < SECONDS_IN_DAY) {
            // Don't update last activity if it's the same day to prevent gaming
            return BASE_MULTIPLIER + _getStreakBonus(consecutiveDays[user]);
        }
        
        // If activity is next day, increase streak
        if (timeDiff >= SECONDS_IN_DAY && timeDiff < 2 * SECONDS_IN_DAY) {
            consecutiveDays[user]++;
            userLastActivity[user] = currentTime;
            emit StreakUpdated(user, consecutiveDays[user]);
            return BASE_MULTIPLIER + _getStreakBonus(consecutiveDays[user]);
        }
        
        // If more than 2 days, reset streak
        consecutiveDays[user] = 1;
        userLastActivity[user] = currentTime;
        emit StreakUpdated(user, 1);
        return BASE_MULTIPLIER;
    }
    
    function _getStreakBonus(uint256 streak) internal pure returns (uint256) {
        // Every day adds 10% bonus, capped at 400% (5x total with base)
        uint256 bonus = (streak - 1) * 10;
        return bonus > (MAX_STREAK_MULTIPLIER - BASE_MULTIPLIER) 
            ? (MAX_STREAK_MULTIPLIER - BASE_MULTIPLIER) 
            : bonus;
    }
    
    function _getVIPTierBonus(address user) internal view returns (uint256) {
        VIPTier tier = getUserTier(user);
        
        if (tier == VIPTier.Bronze) return 5;   // 5% bonus
        if (tier == VIPTier.Silver) return 10;  // 10% bonus
        if (tier == VIPTier.Gold) return 20;    // 20% bonus
        if (tier == VIPTier.Diamond) return 50; // 50% bonus
        
        return 0; // No bonus for None tier
    }
    
    function _checkTierUpgrade(address user) internal {
        VIPTier currentTier = getUserTier(user);
        uint256 totalPoints = userTotalPoints[user];
        
        if (currentTier == VIPTier.None && totalPoints >= BRONZE_THRESHOLD) {
            emit TierUpgrade(user, "Bronze");
        } else if (currentTier == VIPTier.Bronze && totalPoints >= SILVER_THRESHOLD) {
            emit TierUpgrade(user, "Silver");
        } else if (currentTier == VIPTier.Silver && totalPoints >= GOLD_THRESHOLD) {
            emit TierUpgrade(user, "Gold");
        } else if (currentTier == VIPTier.Gold && totalPoints >= DIAMOND_THRESHOLD) {
            emit TierUpgrade(user, "Diamond");
        }
    }
    
    // View functions
    function getUserTier(address user) public view returns (VIPTier) {
        uint256 totalPoints = userTotalPoints[user];
        
        if (totalPoints >= DIAMOND_THRESHOLD) return VIPTier.Diamond;
        if (totalPoints >= GOLD_THRESHOLD) return VIPTier.Gold;
        if (totalPoints >= SILVER_THRESHOLD) return VIPTier.Silver;
        if (totalPoints >= BRONZE_THRESHOLD) return VIPTier.Bronze;
        
        return VIPTier.None;
    }
    
    function getUserMultiplier(address user) public view returns (uint256) {
        uint256 streakBonus = _getStreakBonus(consecutiveDays[user]);
        uint256 vipBonus = _getVIPTierBonus(user);
        return BASE_MULTIPLIER + streakBonus + vipBonus;
    }
    
    function getUserStats(address user) public view returns (
        uint256 totalPoints,
        uint256 currentStreak,
        VIPTier tier,
        uint256 multiplier,
        uint256 lastActivity
    ) {
        return (
            userTotalPoints[user],
            consecutiveDays[user],
            getUserTier(user),
            getUserMultiplier(user),
            userLastActivity[user]
        );
    }
}