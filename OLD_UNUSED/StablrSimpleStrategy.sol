//SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {

    function totalSupply() external view returns (uint256);
    
    function symbol() external view returns(string memory);
    
    function name() external view returns(string memory);

    /**
     * @dev Returns the amount of tokens owned by `account`.
     */
    function balanceOf(address account) external view returns (uint256);
    
    /**
     * @dev Returns the number of decimal places
     */
    function decimals() external view returns (uint8);

    /**
     * @dev Moves `amount` tokens from the caller's account to `recipient`.
     *
     * Returns a boolean value indicating whether the operation succeeded.
     *
     * Emits a {Transfer} event.
     */
    function transfer(address recipient, uint256 amount) external returns (bool);

    /**
     * @dev Returns the remaining number of tokens that `spender` will be
     * allowed to spend on behalf of `owner` through {transferFrom}. This is
     * zero by default.
     *
     * This value changes when {approve} or {transferFrom} are called.
     */
    function allowance(address owner, address spender) external view returns (uint256);

    /**
     * @dev Sets `amount` as the allowance of `spender` over the caller's tokens.
     *
     * Returns a boolean value indicating whether the operation succeeded.
     *
     * IMPORTANT: Beware that changing an allowance with this method brings the risk
     * that someone may use both the old and the new allowance by unfortunate
     * transaction ordering. One possible solution to mitigate this race
     * condition is to first reduce the spender's allowance to 0 and set the
     * desired value afterwards:
     * https://github.com/ethereum/EIPs/issues/20#issuecomment-263524729
     *
     * Emits an {Approval} event.
     */
    function approve(address spender, uint256 amount) external returns (bool);

    /**
     * @dev Moves `amount` tokens from `sender` to `recipient` using the
     * allowance mechanism. `amount` is then deducted from the caller's
     * allowance.
     *
     * Returns a boolean value indicating whether the operation succeeded.
     *
     * Emits a {Transfer} event.
     */
    function transferFrom(address sender, address recipient, uint256 amount) external returns (bool);

    /**
     * @dev Emitted when `value` tokens are moved from one account (`from`) to
     * another (`to`).
     *
     * Note that `value` may be zero.
     */
    event Transfer(address indexed from, address indexed to, uint256 value);

    /**
     * @dev Emitted when the allowance of a `spender` for an `owner` is set by
     * a call to {approve}. `value` is the new allowance.
     */
    event Approval(address indexed owner, address indexed spender, uint256 value);
}

interface IBeefyVault {
    function want() external view returns (IERC20);
    function getPricePerFullShare() external view returns (uint256);
    function depositAll() external;
    function deposit(uint _amount) external;
    function withdrawAll() external;
    function withdraw(uint256 _shares) external;
    function balanceOf(address _owner) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

contract StablrStrategy {

    address public vault;
    address public immutable want;       // 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913 - USDC
    address public immutable strategy;   // 0xf779fBa773b28472749c071C5185e99014850406 - Beefy USDC Vault

    string public name;
    string public symbol;
    uint8 public immutable decimals;

    mapping ( address => uint256 ) public userShares;
    mapping ( address => uint256 ) public userDepositsWANT;
    mapping ( address => uint256 ) public userWithdrawalsWANT;
    uint256 public totalShares;

    bool public isDeprecated;

    event Deposit(address indexed user, uint256 amount, uint256 shares);
    event Withdrawal(address indexed user, uint256 shares, uint256 assetsWithdrawn);
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Deprecated(bool isDeprecated);
    event VaultSet(address indexed vault);

    modifier onlyVault() {
        require(msg.sender == vault, "Only vault can call this function");
        _;
    }

    constructor(address _strategy) {
        vault = msg.sender;
        strategy = _strategy;
        want = address(IBeefyVault(_strategy).want());
        name = string.concat("Stablr ", IERC20(want).name());
        symbol = string.concat("stablr-", IERC20(want).symbol());
        decimals = IERC20(want).decimals();
    }

    function setVault(address _vault) external onlyVault {
        vault = _vault;
        emit VaultSet(_vault);
    }
    
    function balanceOf(address _owner) public view returns (uint256) {
        return userShares[_owner];
    }

    function balanceOfWant(address _owner) public view returns (uint256) {
        return IERC20(want).balanceOf(_owner);
    }

    function balanceOfWantInStrategy(address _owner) public view returns (uint256) {
        return userShares[_owner] * getPricePerFullShare() / 1e18;
    }

    function totalSupply() public view returns (uint256) {
        return totalShares;
    }

    function totalSupplyInStrategy() external view returns (uint256) {
        return totalShares * getPricePerFullShare() / 1e18;
    }

    /**
     * @notice Withdraw all assets from the vault and credit the holders
     * @dev Only the vault can call this function. Useful for when strategies are being replaced or migrated.
     */
    function withdrawAllAndCreditHolders() external onlyVault {
        IBeefyVault(strategy).withdrawAll();
        isDeprecated = true;
        emit Deprecated(true);
    }

    function claimAssets() external {
        require(isDeprecated, "Strategy is not deprecated");
        _claimAssets(msg.sender);
    }

    function claimAssetsBatch(address[] calldata users) external {
        require(isDeprecated, "Strategy is not deprecated");
        for (uint256 i = 0; i < users.length; i++) {
            _claimAssets(users[i]);
        }
    }

    function _claimAssets(address user) internal {
        // allow holders to redeem their shares -> also allow for publicly callable function since it only credits holders!
        uint256 shares = userShares[user];
        require(shares > 0, "No shares to claim");

        uint256 totalAssets = IERC20(want).balanceOf(address(this));
        require(totalAssets > 0, "No assets to claim");

        uint256 shareOfAssets = ( shares * totalAssets ) / totalShares;
        require(shareOfAssets > 0, "Share of assets is 0");

        // deduct the shares from the user
        userShares[user] = 0;
        totalShares -= shares;

        // transfer the assets to the user
        IERC20(want).transfer(user, shareOfAssets);
        emit Withdrawal(user, shares, shareOfAssets);
        emit Transfer(user, address(0), shares);
    }

    function depositAll() external {
        deposit(msg.sender, IERC20(want).balanceOf(msg.sender));
    }

    function deposit(address user, uint256 _amount) public {
        require(!isDeprecated, "Strategy is deprecated");

        // ensure balance and allowance
        require(IERC20(want).balanceOf(msg.sender) >= _amount, "Insufficient balance");
        require(IERC20(want).allowance(msg.sender, address(this)) >= _amount, "Insufficient allowance");

        // track amount received
        uint256 balanceWantBefore = IERC20(want).balanceOf(address(this));
        require(IERC20(want).transferFrom(msg.sender, address(this), _amount), "Transfer failed");
        uint256 balanceWantAfter = IERC20(want).balanceOf(address(this));
        require(balanceWantAfter > balanceWantBefore, "Transfer failed");
        uint256 amountReceived = balanceWantAfter - balanceWantBefore;

        // track amount deposited into vault
        uint256 balanceBefore = shareBalanceInStrategy();
        IBeefyVault(strategy).deposit(amountReceived);
        uint256 balanceAfter = shareBalanceInStrategy();
        require(balanceAfter > balanceBefore, "Deposit failed");

        // determine how many shares were minted
        uint256 shares = balanceAfter - balanceBefore;

        // credit the user with their shares
        unchecked {
            userShares[user] += shares;
            totalShares += shares;
            userDepositsWANT[user] += _amount;
        }
        emit Deposit(user, amountReceived, shares);
        emit Transfer(address(0), user, shares);
    }

    function withdraw(uint256 _shares) external returns (uint256 assetsWithdrawn) {
        require(userShares[msg.sender] >= _shares, "Insufficient shares");
        require(_shares > 0, "Invalid shares");
        require(!isDeprecated, "Strategy is deprecated");

        // deduct the shares from the user
        unchecked {
            userShares[msg.sender] -= _shares;
            totalShares -= _shares;
        }

        // want balance before withdrawal
        uint256 wantBalanceBefore = IERC20(want).balanceOf(address(this));

        // withdraw the assets from the strategy
        IBeefyVault(strategy).withdraw(_shares);

        // want balance after withdrawal
        uint256 wantBalanceAfter = IERC20(want).balanceOf(address(this));
        require(wantBalanceAfter > wantBalanceBefore, "Withdrawal failed");

        // determine how many assets were withdrawn
        assetsWithdrawn = wantBalanceAfter - wantBalanceBefore;

        unchecked {
            userWithdrawalsWANT[msg.sender] += assetsWithdrawn;
        }

        // transfer the assets to the user OR swap for USDC
        IERC20(want).transfer(msg.sender, assetsWithdrawn);
        emit Withdrawal(msg.sender, _shares, assetsWithdrawn);
        emit Transfer(msg.sender, address(0), _shares);
    }

    function valueOfShares(uint256 _shares) public view returns (uint256) {
        return _shares * getPricePerFullShare() / 1e18;
    }

    function getPricePerFullShare() public view returns (uint256) {
        return IBeefyVault(strategy).getPricePerFullShare();
    }

    function shareBalanceInStrategy() public view returns (uint256) {
        return IBeefyVault(strategy).balanceOf(address(this));
    }

    function getStrategyTVL() external view returns (uint256) {
        return IBeefyVault(strategy).totalSupply() * getPricePerFullShare() / 1e18;
    }

    function getStrategyTotalSupply() external view returns (uint256) {
        return IBeefyVault(strategy).totalSupply();
    }

    function wantBalanceInStrategy() public view returns (uint256) {
        return shareBalanceInStrategy() * getPricePerFullShare() / 1e18;
    }
}