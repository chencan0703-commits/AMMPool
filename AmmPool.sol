// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title An AMM liquidity pool based on the constant product formula (x * y = k)
 * @dev This contract inherits from ERC20 to issue LP tokens to liquidity providers, representing their share.
 * @dev It uses ReentrancyGuard to prevent re-entrancy attacks.
 */
contract AMMPool is ERC20, ReentrancyGuard {
    // --- State Variables ---

    IERC20 public immutable token0; // The contract interface for the first token (e.g., WETH)
    IERC20 public immutable token1; // The contract interface for the second token (e.g., DAI or another ERC20)

    uint256 public reserve0; // The reserve of token0
    uint256 public reserve1; // The reserve of token1

    uint256 private constant MINIMUM_LIQUIDITY = 10**3; // A small amount of liquidity is locked initially to avoid division-by-zero errors.

    // --- Events ---
    event Mint(address indexed sender, uint256 amount0, uint256 amount1);
    event Burn(address indexed sender, uint256 amount0, uint256 amount1, address indexed to);
    event Swap(
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address indexed to
    );
    event Sync(uint256 reserve0, uint256 reserve1);

    // --- Constructor ---

    /**
     * @dev Initializes the two tokens for the trading pair.
     * @param _token0Address The address of the first token (e.g., WETH)
     * @param _token1Address The address of the second token (e.g., DAI)
     */
    constructor(address _token0Address, address _token1Address) ERC20("AMM_LP_Token", "ALP") {
        require(_token0Address != address(0) && _token1Address != address(0), "AMM: ZERO_ADDRESS");
        require(_token0Address != _token1Address, "AMM: IDENTICAL_ADDRESSES");
        
        // For easier management, tokens are sorted by address. token0 will always have a smaller address than token1.
        (token0, token1) = _token0Address < _token1Address 
            ? (IERC20(_token0Address), IERC20(_token1Address)) 
            : (IERC20(_token1Address), IERC20(_token0Address));
    }

    // --- Core External Functions ---

    /**
     * @notice Adds liquidity to the pool. The user provides two types of tokens and receives LP tokens in return.
     * @dev This function expects tokens to be transferred to this contract *before* it is called.
     * @param to The address that will receive the LP tokens.
     * @return liquidity The amount of newly minted LP tokens.
     */
    function addLiquidity(address to) external nonReentrant returns (uint256 liquidity) {
        // 1. Get the old reserve balances before any updates.
        uint256 _reserve0 = reserve0;
        uint256 _reserve1 = reserve1;

        // 2. Get the current, up-to-date balances.
        uint256 balance0 = token0.balanceOf(address(this));
        uint256 balance1 = token1.balanceOf(address(this));
        
        // 3. Calculate the amount of tokens the user has actually deposited (current balance - old reserve).
        uint256 amount0 = balance0 - _reserve0;
        uint256 amount1 = balance1 - _reserve1;
        
        require(amount0 > 0 && amount1 > 0, "AMM: INSUFFICIENT_LIQUIDITY_ADDED");

        // 4. Calculate the amount of LP tokens to mint.
        uint256 _totalSupply = totalSupply();
        if (_totalSupply == 0) {
            // First time adding liquidity
            liquidity = sqrt(amount0 * amount1) - MINIMUM_LIQUIDITY;
            // Lock a small amount of LP tokens forever by sending them to a dead address.
            // Modern OpenZeppelin versions prohibit sending to address(0).
            _mint(address(1), MINIMUM_LIQUIDITY);
        } else {
            // Subsequent liquidity additions are proportional. (multiplication before division to preserve precision)
            liquidity = min((amount0 * _totalSupply) / _reserve0, (amount1 * _totalSupply) / _reserve1);
        }

        require(liquidity > 0, "AMM: INSUFFICIENT_LIQUIDITY_MINTED");

        // 5. Mint the LP tokens to the provider.
        _mint(to, liquidity);

        // 6. Update the reserves to the new balances only after all calculations are complete.
        _updateReserves(balance0, balance1);

        emit Mint(msg.sender, amount0, amount1);
    }
    
    /**
     * @notice Burns LP tokens to remove a proportional amount of underlying assets from the pool.
     * @param liquidity The amount of LP tokens to burn.
     * @return amount0 The amount of token0 returned.
     * @return amount1 The amount of token1 returned.
     */
    function removeLiquidity(uint256 liquidity) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        require(liquidity > 0, "AMM: INSUFFICIENT_LIQUIDITY");

        // Cache the state before burning, which is used for calculations.
        uint256 _reserve0 = reserve0;
        uint256 _reserve1 = reserve1;
        uint256 _totalSupply = totalSupply(); // Get total supply before the burn.

        // 1. Burn the specified amount of LP tokens directly from the caller (msg.sender).
        // This step checks if msg.sender has a sufficient balance and will fail if not.
        _burn(msg.sender, liquidity); 
        
        // 2. Calculate the amount of underlying tokens to return based on the pre-burn state.
        amount0 = (liquidity * _reserve0) / _totalSupply;
        amount1 = (liquidity * _reserve1) / _totalSupply;

        require(amount0 > 0 && amount1 > 0, "AMM: INSUFFICIENT_AMOUNTS");

        // 3. Transfer the calculated amounts of tokens back to the user.
        _safeTransfer(token0, msg.sender, amount0);
        _safeTransfer(token1, msg.sender, amount1);
        
        // 4. Update the reserve state.
        _updateReserves(token0.balanceOf(address(this)), token1.balanceOf(address(this)));

        emit Burn(msg.sender, amount0, amount1, msg.sender);
    }

    /**
     * @notice Swaps an exact amount of an input token for an amount of the output token.
     * @param amountIn The amount of the input token.
     * @param tokenIn The address of the input token.
     * @param to The address that will receive the output tokens.
     */
    function swap(uint256 amountIn, address tokenIn, address to) external nonReentrant {
        require(amountIn > 0, "AMM: INSUFFICIENT_INPUT_AMOUNT");
        require(tokenIn == address(token0) || tokenIn == address(token1), "AMM: INVALID_TOKEN");
        
        // 1. Transfer the input token from the user to this contract.
        if (tokenIn == address(token0)) {
            _safeTransferFrom(token0, msg.sender, address(this), amountIn);
        } else {
            _safeTransferFrom(token1, msg.sender, address(this), amountIn);
        }

        // 2. Calculate the output amount based on the constant product formula.
        // This is a simple implementation without fees.
        uint256 amountOut;
        uint256 _reserve0 = reserve0;
        uint256 _reserve1 = reserve1;
        if (tokenIn == address(token0)) {
            // Swapping token0 for token1
            uint256 newReserve0 = _reserve0 + amountIn;
            uint256 newReserve1 = (_reserve0 * _reserve1) / newReserve0;
            amountOut = _reserve1 - newReserve1;
            _safeTransfer(token1, to, amountOut);
        } else {
            // Swapping token1 for token0
            uint256 newReserve1 = _reserve1 + amountIn;
            uint256 newReserve0 = (_reserve0 * _reserve1) / newReserve1;
            amountOut = _reserve0 - newReserve0;
            _safeTransfer(token0, to, amountOut);
        }
        require(amountOut > 0, "AMM: INSUFFICIENT_OUTPUT_AMOUNT");

        // 3. Update the reserves.
        _updateReserves(token0.balanceOf(address(this)), token1.balanceOf(address(this)));

        // 4. Emit the event (simplified version).
        if (tokenIn == address(token0)) {
            emit Swap(msg.sender, amountIn, 0, 0, amountOut, to);
        } else {
            emit Swap(msg.sender, 0, amountIn, amountOut, 0, to);
        }
    }


    // --- Internal and Helper Functions ---

    function _updateReserves(uint256 _reserve0, uint256 _reserve1) private {
        reserve0 = _reserve0;
        reserve1 = _reserve1;
        emit Sync(reserve0, reserve1);
    }
    
    // A safe transfer function to handle ERC20 tokens that do not return a boolean.
    function _safeTransfer(IERC20 token, address to, uint256 value) private {
        (bool success, bytes memory data) = address(token).call(abi.encodeWithSignature("transfer(address,uint256)", to, value));
        require(success && (data.length == 0 || abi.decode(data, (bool))), "AMM: TRANSFER_FAILED");
    }

    // A safe transferFrom function.
    function _safeTransferFrom(IERC20 token, address from, address to, uint256 value) private {
        (bool success, bytes memory data) = address(token).call(abi.encodeWithSignature("transferFrom(address,address,uint256)", from, to, value));
        require(success && (data.length == 0 || abi.decode(data, (bool))), "AMM: TRANSFER_FROM_FAILED");
    }

    // Helper function for square root, using Babylonian method.
    function sqrt(uint y) internal pure returns (uint z) {
        if (y > 3) {
            z = y;
            uint x = y / 2 + 1;
            while (x < z) {
                z = x;
                x = (y / x + x) / 2;
            }
        } else if (y != 0) {
            z = 1;
        }
    }

    // Helper function to find the minimum of two numbers.
    function min(uint x, uint y) internal pure returns (uint) {
        return x < y ? x : y;
    }
}