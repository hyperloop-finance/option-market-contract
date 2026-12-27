// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {ArbitrumOne as A} from "../src/pilot/ArbitrumOne.sol";
import {IFactory, IPool, IPositionManager} from "../src/interfaces/IUniswapV3.sol";
import {IToken} from "../src/interfaces/IToken.sol";

interface IForkVM {
    function deal(address who, uint256 balance) external;
    function prank(address who) external;
    function makePersistent(address who) external;
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
    function rollFork(uint256 height) external;
}

interface IAsset is IToken {
    function deposit() external payable;
    function approve(address spender, uint256 amount) external returns (bool);
    function allowance(address holder, address spender) external view returns (uint256);
}

interface IRouter {
    struct Swap {
        address input;
        address output;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(Swap calldata params) external payable returns (uint256);
}

abstract contract PinnedFork {
    IForkVM internal constant vm = IForkVM(address(uint160(uint256(keccak256("hevm cheat code")))));
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant ROUTER = 0xE592427A0AEce92De3Edee1F18E0157C05861564;
    uint256 internal constant END = 537059517;

    function checkStart() internal view {
        require(block.chainid == 42161 && block.timestamp == 1798254861, "use the opening fork block");
        require(IPositionManager(A.MANAGER).factory() == A.FACTORY);
        require(IFactory(A.FACTORY).getPool(A.WBTC, A.USDC, A.FEE) == A.POOL);
        require(IToken(A.WBTC).decimals() == 8 && IToken(A.USDC).decimals() == 6);
        (, int24 tick,,,,, bool unlocked) = IPool(A.POOL).slot0();
        require(tick > 0 && unlocked);
    }

    // Only local, synthetic ETH is endowed. Acquire the real ERC-20 implementations
    // via the pinned router. No funded account impersonation, key or broadcast.
    function source(address out, uint256 amount, uint256 minimum) internal returns (uint256 got) {
        vm.deal(address(this), amount);
        IAsset(WETH).deposit{value: amount}();
        require(IAsset(WETH).approve(ROUTER, amount));
        uint256 prior = IToken(out).balanceOf(address(this));
        got = IRouter(ROUTER)
            .exactInputSingle(IRouter.Swap(WETH, out, 500, address(this), block.timestamp, amount, minimum, 0));
        require(got >= minimum && IToken(out).balanceOf(address(this)) == prior + got);
        require(IAsset(WETH).allowance(address(this), ROUTER) == 0);
    }
}

contract ArbitrumAssetsTest is PinnedFork {
    function testPinnedAssetsAndSwaps() external {
        checkStart();
        source(A.USDC, 0.5 ether, 200e6);
        source(A.WBTC, 0.2 ether, 200000);
    }
}
