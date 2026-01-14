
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

    address public immutable want;       // USDC 
    address public immutable strategy;   // Beefy Vault 0xf779fBa773b28472749c071C5185e99014850406

    string public name;
    string public symbol;
    uint8 public immutable decimals;

    // Wrapper shares (NOT beefy shares)
    mapping(address => uint256) public userShares;
    uint256 public totalShares;

    // Analytics (kept from your interface)
    mapping(address => uint256) public userDepositsWANT;     // total deposited (want)
    mapping(address => uint256) public userWithdrawalsWANT;  // total withdrawn (want)

    bool public isDeprecated;

    // ---- Performance fee (Option B) ----
    address public feeRecipient;
    address public keeper;                 // optional keeper
    uint16  public performanceFeeBps;      // e.g. 1000 = 10%, 2000 = 20%
    uint256 public highWaterMarkPps;       // wrapper PPS (1e18)

    // ---- Smooth "gross" display index (per-user, avoids dips at fee mint) ----
    // feeDilutionIndex only changes when fees mint:
    // - increases by factor (S_post / S_pre)
    // - userFeeIndex snapshots on entry/position change so new deposits don't get "retroactive gross"
    uint256 public feeDilutionIndex; // 1e18
    mapping(address => uint256) public userFeeIndex; // 1e18

    // optional: track what fee recipient minted (analytics)
    uint256 public totalFeesMintedShares;

    // ---- Events ----
    event Deposit(address indexed user, uint256 amount, uint256 shares);
    event Withdrawal(address indexed user, uint256 shares, uint256 assetsWithdrawn);

    // You used this like ERC20 events; keep them for UI parity
    event Transfer(address indexed from, address indexed to, uint256 value);

    event Deprecated(bool isDeprecated);
    event VaultSet(address indexed vault);

    event FeeParamsSet(address indexed recipient, uint16 performanceFeeBps, address indexed keeper);
    event FeesCrystallized(uint256 assets, uint256 ppsBefore, uint256 ppsAfter, uint256 feeValue, uint256 feeSharesMinted);

    modifier onlyVault() {
        require(msg.sender == vault, "Only vault");
        _;
    }

    modifier onlyVaultOrKeeper() {
        require(msg.sender == vault || msg.sender == keeper, "Only vault/keeper");
        _;
    }

    constructor(address _strategy) {
        vault = msg.sender;
        strategy = _strategy;
        want = address(IBeefyVault(_strategy).want());

        name = string.concat("Stablr ", IERC20(want).name());
        symbol = string.concat("stablr-", IERC20(want).symbol());
        decimals = IERC20(want).decimals();

        // initialize indices
        feeDilutionIndex = 1e18;
        highWaterMarkPps = 1e18; // will be corrected on first crystallization/deposit
        // feeRecipient defaults to vault (can be changed)
        feeRecipient = msg.sender;
        performanceFeeBps = 2000;
    }

    // ---------------- Admin ----------------

    function setVault(address _vault) external onlyVault {
        vault = _vault;
        emit VaultSet(_vault);
    }

    function setKeeper(address _keeper) external onlyVault {
        keeper = _keeper;
        emit FeeParamsSet(feeRecipient, performanceFeeBps, _keeper);
    }

    function setFeeRecipient(address _feeRecipient) external onlyVault {
        feeRecipient = _feeRecipient;
        emit FeeParamsSet(_feeRecipient, performanceFeeBps, keeper);
    }

    function setPerformanceFeeBps(uint16 _performanceFeeBps) external onlyVault {
        require(_performanceFeeBps <= 5000, "fee too high");
        performanceFeeBps = _performanceFeeBps;
        emit FeeParamsSet(feeRecipient, _performanceFeeBps, keeper);
    }

    // ---------------- Views ----------------

    function balanceOf(address _owner) public view returns (uint256) {
        return userShares[_owner];
    }

    function balanceOfWant(address _owner) public view returns (uint256) {
        return IERC20(want).balanceOf(_owner);
    }

    /// @notice Current wrapper PPS (net, after fees). 1e18 scaled.
    function pricePerShare() public view returns (uint256) {
        if (totalShares == 0) return 1e18;
        return totalAssets() * 1e18 / totalShares;
    }

    /// @notice Net value of user's shares in WANT (this can step down when fees mint).
    function balanceOfWantInStrategy(address _owner) public view returns (uint256) {
        if (totalShares == 0) return 0;
        return userShares[_owner] * totalAssets() / totalShares;
    }

    /// @notice Smooth "gross" value since the user's entry (doesn't dip on fee mint).
    function grossBalanceOfWantInStrategy(address _owner) public view returns (uint256) {
        uint256 netVal = balanceOfWantInStrategy(_owner);
        if (netVal == 0) return 0;

        uint256 u = userFeeIndex[_owner];
        if (u == 0) u = feeDilutionIndex; // if never set, treat as entered now

        // gross = net * (D / u)
        uint256 multiplier = ( feeDilutionIndex * 1e18 ) / u; // 1e18
        return ( netVal * multiplier ) / 1e18;
    }

    /// @notice Rough estimate of what fee minting has cost this user since entry.
    function feesTakenFromUserEstimate(address _owner) external view returns (uint256) {
        uint256 grossVal = grossBalanceOfWantInStrategy(_owner);
        uint256 netVal = balanceOfWantInStrategy(_owner);
        if (grossVal <= netVal) return 0;
        return grossVal - netVal;
    }

    function totalSupply() public view returns (uint256) {
        return totalShares;
    }

    /// @notice Total WANT backing wrapper shares (includes idle WANT + beefy position).
    function totalAssets() public view returns (uint256) {
        uint256 idle = IERC20(want).balanceOf(address(this));
        uint256 beefyShares = shareBalanceInStrategy();
        if (beefyShares == 0) return idle;

        uint256 ppfs = getPricePerFullShare(); // 1e18
        uint256 inBeefy = ( beefyShares * ppfs ) / 1e18;
        return idle + inBeefy;
    }

    // Keep these around for your existing external usage:
    function totalSupplyInStrategy() external view returns (uint256) {
        return totalAssets();
    }

    function valueOfShares(uint256 _shares) public view returns (uint256) {
        if (totalShares == 0) return 0;
        return _shares * totalAssets() / totalShares;
    }

    // Beefy helpers (same names)
    function getPricePerFullShare() public view returns (uint256) {
        return IBeefyVault(strategy).getPricePerFullShare();
    }

    /// @notice Beefy vault share balance held by this wrapper.
    function shareBalanceInStrategy() public view returns (uint256) {
        return IBeefyVault(strategy).balanceOf(address(this));
    }

    function wantBalanceInStrategy() public view returns (uint256) {
        // same as totalAssets, but kept for interface parity
        return totalAssets();
    }

    function getStrategyTVL() external view returns (uint256) {
        return IBeefyVault(strategy).totalSupply() * getPricePerFullShare() / 1e18;
    }

    function getStrategyTotalSupply() external view returns (uint256) {
        return IBeefyVault(strategy).totalSupply();
    }

    // ---------------- Deprecation (kept mostly identical) ----------------

    /**
     * @notice Withdraw all assets from Beefy into this contract and set deprecated.
     * @dev Only vault. After this, users can claimAssets proportional to wrapper shares.
     */
    function withdrawAllAndCreditHolders() external onlyVault {
        // optional: crystallize first so fees are taken before exit
        _crystallizeFeesInternal();

        IBeefyVault(strategy).withdrawAll();
        isDeprecated = true;
        emit Deprecated(true);
    }

    function withdrawAllAndCreditHoldersEMERGENCY() external onlyVault {
        IBeefyVault(strategy).withdrawAll();
        isDeprecated = true;
        emit Deprecated(true);
    }

    function claimAssets() external {
        require(isDeprecated, "Not deprecated");
        _claimAssets(msg.sender);
    }

    function claimAssetsBatch(address[] calldata users) external {
        require(isDeprecated, "Not deprecated");
        for (uint256 i = 0; i < users.length; i++) {
            _claimAssets(users[i]);
        }
    }

    function _claimAssets(address user) internal {
        uint256 shares = userShares[user];
        require(shares > 0, "No shares");

        uint256 assets = IERC20(want).balanceOf(address(this));
        require(assets > 0, "No assets");

        uint256 shareOfAssets = (shares * assets) / totalShares;
        require(shareOfAssets > 0, "Share=0");

        // burn wrapper shares
        userShares[user] = 0;
        totalShares -= shares;

        IERC20(want).transfer(user, shareOfAssets);

        emit Withdrawal(user, shares, shareOfAssets);
        emit Transfer(user, address(0), shares);
    }

    // ---------------- Fee crystallization ----------------

    /**
     * @notice Keeper/vault callable fee crystallization.
     * @dev Mints wrapper shares to feeRecipient based on increase in wrapper PPS above HWM.
     */
    function crystallizeFees() external onlyVaultOrKeeper {
        _crystallizeFeesInternal();
    }

    function _crystallizeFeesInternal() internal {
        if (performanceFeeBps == 0) {
            // still keep HWM roughly aligned to avoid weirdness
            if (totalShares > 0) highWaterMarkPps = pricePerShare();
            return;
        }

        uint256 S = totalShares;
        if (S == 0) {
            // nothing to fee; align HWM
            highWaterMarkPps = 1e18;
            return;
        }

        uint256 A = totalAssets(); // want units
        if (A == 0) return;

        uint256 ppsBefore = A * 1e18 / S;
        uint256 hwm = highWaterMarkPps;

        // initialize HWM if needed
        if (hwm == 0 || hwm == type(uint256).max) {
            highWaterMarkPps = ppsBefore;
            return;
        }

        if (ppsBefore <= hwm) {
            // no new profit above HWM; keep HWM at current if you prefer, but classic HWM keeps it.
            return;
        }

        // profit = (pps - hwm) * S / 1e18
        uint256 profit = ( (ppsBefore - hwm) * S ) / 1e18;
        if (profit == 0) return;

        uint256 feeValue = profit * performanceFeeBps / 10_000;
        if (feeValue == 0) {
            highWaterMarkPps = ppsBefore;
            return;
        }

        // s = feeValue * S / (A - feeValue)
        if (feeValue >= A) return; // safety
        uint256 feeShares = ( feeValue * S ) / (A - feeValue);
        if (feeShares == 0) {
            highWaterMarkPps = ppsBefore;
            return;
        }

        // ---- update global dilution index so "gross" metric doesn't dip ----
        // D := D * (S_post / S_pre)
        uint256 S_pre = S;
        uint256 S_post = S_pre + feeShares;
        feeDilutionIndex = ( feeDilutionIndex * S_post ) / S_pre; // 1e18 scaled stays 1e18-ish

        // mint wrapper shares to feeRecipient (and update their user index with weighted logic)
        _mintShares(feeRecipient, feeShares);

        totalFeesMintedShares += feeShares;

        // Update HWM to post-fee PPS so we don't charge twice on the same gains.
        // Assets A unchanged, shares increased to S_post:
        uint256 ppsAfter = ( A * 1e18 ) / S_post;
        highWaterMarkPps = ppsAfter;

        emit FeesCrystallized(A, ppsBefore, ppsAfter, feeValue, feeShares);
    }

    // ---------------- Deposits / Withdraws ----------------

    function depositAll() external {
        deposit(msg.sender, IERC20(want).balanceOf(msg.sender));
    }

    /**
     * @notice Deposit WANT and mint wrapper shares. Underlying is deposited into Beefy.
     * @dev Shares minted keep PPS stable. Calls crystallizeFees first to keep accounting clean.
     */
    function deposit(address user, uint256 _amount) public {
        require(!isDeprecated, "Deprecated");
        require(_amount > 0, "amount=0");

        // crystallize first (smaller fee steps, cleaner accounting)
        _crystallizeFeesInternal();

        // ensure balance/allowance
        require(IERC20(want).balanceOf(msg.sender) >= _amount, "Insufficient bal");
        require(IERC20(want).allowance(msg.sender, address(this)) >= _amount, "Insufficient allowance");

        // pull WANT (support fee-on-transfer by measuring received)
        uint256 wantBefore = IERC20(want).balanceOf(address(this));
        require(IERC20(want).transferFrom(msg.sender, address(this), _amount), "transferFrom failed");
        uint256 wantAfter = IERC20(want).balanceOf(address(this));
        require(wantAfter > wantBefore, "No want received");
        uint256 amountReceived = wantAfter - wantBefore;

        // compute shares to mint based on pre-deposit pool
        uint256 sharesToMint;
        uint256 A_before = totalAssets() - amountReceived; // safe: amount is now idle in contract
        uint256 S_before = totalShares;

        if (S_before == 0 || A_before == 0) {
            // first deposit: 1 share == 1 WANT unit
            sharesToMint = amountReceived;
            // set indexes so future "gross" math works
            if (highWaterMarkPps == 0) highWaterMarkPps = 1e18;
            if (feeDilutionIndex == 0) feeDilutionIndex = 1e18;
        } else {
            sharesToMint = ( amountReceived * S_before ) / A_before;
            require(sharesToMint > 0, "shares=0");
        }

        // deposit into Beefy (all received)
        // Approve pattern: if you want max approve, you can do it once externally;
        // keeping simple here
        require(IERC20(want).approve(strategy, amountReceived), "approve failed");
        IBeefyVault(strategy).deposit(amountReceived);

        // mint wrapper shares
        _mintShares(user, sharesToMint);

        // analytics
        unchecked { userDepositsWANT[user] += amountReceived; }

        emit Deposit(user, amountReceived, sharesToMint);
        emit Transfer(address(0), user, sharesToMint);

        // align HWM on first deposit if it was placeholder
        if (totalShares > 0 && highWaterMarkPps == 1e18) {
            highWaterMarkPps = pricePerShare();
        }
    }

    function withdrawAll() external returns (uint256 assetsWithdrawn) {
        require(userShares[msg.sender] > 0, 'No Shares');
        return withdraw(userShares[msg.sender]);
    }

    /**
     * @notice Burn wrapper shares and withdraw proportional underlying from Beefy.
     * @dev Withdrawal is net of fees already crystallized via share minting.
     */
    function withdraw(uint256 _shares) public returns (uint256 assetsWithdrawn) {
        require(!isDeprecated, "Deprecated");
        require(_shares > 0, "shares=0");
        require(userShares[msg.sender] >= _shares, "Insufficient shares");

        // crystallize first (keeps fee logic consistent)
        _crystallizeFeesInternal();

        uint256 S_before = totalShares;
        uint256 beefyBefore = shareBalanceInStrategy();

        // burn wrapper shares
        unchecked {
            userShares[msg.sender] -= _shares;
            totalShares -= _shares;
        }

        // If user now has 0 shares, reset their fee index baseline
        if (userShares[msg.sender] == 0) {
            userFeeIndex[msg.sender] = feeDilutionIndex;
        }

        // withdraw proportional beefy shares:
        // beefyOut = beefyBalance * sharesBurned / totalSharesBefore
        uint256 beefyToWithdraw = ( beefyBefore * _shares ) / S_before;

        uint256 wantBalBefore = IERC20(want).balanceOf(address(this));
        if (beefyToWithdraw > 0) {
            IBeefyVault(strategy).withdraw(beefyToWithdraw);
        }
        uint256 wantBalAfter = IERC20(want).balanceOf(address(this));
        require(wantBalAfter > wantBalBefore, "No want out");

        assetsWithdrawn = wantBalAfter - wantBalBefore;

        // transfer to user
        require(IERC20(want).transfer(msg.sender, assetsWithdrawn), "transfer failed");

        unchecked { userWithdrawalsWANT[msg.sender] += assetsWithdrawn; }

        emit Withdrawal(msg.sender, _shares, assetsWithdrawn);
        emit Transfer(msg.sender, address(0), _shares);
    }

    // ---------------- Internal mint w/ user index weighting ----------------

    /**
     * @dev Mints wrapper shares and updates user's fee baseline so "gross" math stays fair.
     *      Weighted baseline means:
     *        - existing shares keep their older baseline
     *        - new shares enter at current feeDilutionIndex (no retroactive "gross")
     */
    function _mintShares(address to, uint256 deltaShares) internal {
        require(to != address(0), "to=0");
        require(deltaShares > 0, "delta=0");

        uint256 D = feeDilutionIndex;
        if (D == 0) D = 1e18;

        uint256 oldShares = userShares[to];
        uint256 oldIndex = userFeeIndex[to];
        if (oldIndex == 0) oldIndex = D;

        // grossSharesOld = oldShares * D / oldIndex
        // grossSharesNew = deltaShares (entered at current D, so multiplier 1)
        // newIndex = ( (oldShares + deltaShares) * D ) / (grossSharesOld + deltaShares)
        uint256 newIndex;
        if (oldShares == 0) {
            newIndex = D;
        } else {
            uint256 grossSharesOld = ( oldShares * D ) / oldIndex;
            uint256 grossSharesTotal = grossSharesOld + deltaShares;
            uint256 newSharesTotal = oldShares + deltaShares;
            newIndex = ( newSharesTotal * D ) / grossSharesTotal;
            if (newIndex == 0) newIndex = D;
        }

        // mint
        unchecked {
            userShares[to] = oldShares + deltaShares;
            totalShares += deltaShares;
        }
        userFeeIndex[to] = newIndex;
    }
}