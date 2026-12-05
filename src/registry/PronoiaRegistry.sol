// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title PronoiaRegistry
/// @notice On-chain address book of one Pronoia deployment on one chain. Deploy scripts record
///         every contract here (name, address, module, version, the chain it watches), so the
///         dashboard, the evidence tool and other contracts can find the live set without a
///         config file. Old versions are kept as history; a name points at its newest entry.
/// @dev    Names are short ASCII identifiers stored as bytes32 ("ReflexExecutor").
contract PronoiaRegistry {
    /// @notice Module codes, shared with the dashboard.
    uint8 public constant CORE = 0;
    uint8 public constant REFLEX = 1;
    uint8 public constant NOUS = 2;
    uint8 public constant ORDERS = 3;
    uint8 public constant SENTINEL = 4;
    uint8 public constant ALERTS = 5;
    uint8 public constant MOCK = 6;

    struct Entry {
        bytes32 name;
        address addr;
        uint8 module;
        uint16 version; // 1, 2, ... per name
        bool deprecated;
        uint64 registeredAt;
        uint64 deployBlock; // block the contract was deployed in, for log scans (0 = unknown)
        uint32 pairedChainId; // chain this contract talks to (e.g. an RC's destination), 0 = none
        address paired; // its counterpart there (e.g. the RC of a callback contract), 0 = none
        string note;
    }

    address public admin;
    address public pendingAdmin;
    /// @notice Addresses allowed to register besides the admin (deploy scripts' keys).
    mapping(address => bool) public isWriter;

    Entry[] internal _entries;
    /// @notice name => index + 1 of its newest entry.
    mapping(bytes32 => uint256) public latestIndex;
    /// @notice address => index + 1 of its entry.
    mapping(address => uint256) public indexOfAddress;
    /// @notice name => every entry index of that name, oldest first.
    mapping(bytes32 => uint256[]) internal _versions;
    bytes32[] internal _names;

    event Registered(
        bytes32 indexed name, address indexed addr, uint8 module, uint16 version, uint256 index, string note
    );
    event Deprecated(bytes32 indexed name, address indexed addr, uint256 index);
    event WriterSet(address indexed writer, bool allowed);
    event RegistryAdminTransferStarted(address indexed previous, address indexed next);
    event RegistryAdminTransferred(address indexed previous, address indexed next);

    error NotWriter();
    error NotAdmin();
    error Unknown();
    error AlreadyRegistered(address addr);
    error BadEntry();

    modifier onlyWriter() {
        if (msg.sender != admin && !isWriter[msg.sender]) revert NotWriter();
        _;
    }

    constructor() {
        admin = msg.sender;
    }

    // ---------------------------------------------------------------- writes

    /// @notice Records `addr` as the newest version of `name`. The previous version stays in
    ///         history and is marked deprecated.
    /// @return index position in the full entry list
    function register(
        bytes32 name,
        address addr,
        uint8 module,
        uint64 deployBlock,
        uint32 pairedChainId,
        address paired,
        string calldata note
    ) external onlyWriter returns (uint256 index) {
        if (name == bytes32(0) || addr == address(0) || module > MOCK) revert BadEntry();
        if (indexOfAddress[addr] != 0) revert AlreadyRegistered(addr);
        uint256 prev = latestIndex[name];
        uint16 version = 1;
        if (prev != 0) {
            Entry storage old = _entries[prev - 1];
            version = old.version + 1;
            if (!old.deprecated) {
                old.deprecated = true;
                emit Deprecated(name, old.addr, prev - 1);
            }
        } else {
            _names.push(name);
        }
        _entries.push(
            Entry(name, addr, module, version, false, uint64(block.timestamp), deployBlock, pairedChainId, paired, note)
        );
        index = _entries.length - 1;
        latestIndex[name] = index + 1;
        indexOfAddress[addr] = index + 1;
        _versions[name].push(index);
        emit Registered(name, addr, module, version, index, note);
    }

    /// @notice Marks the newest entry of `name` as retired without a replacement.
    function deprecate(bytes32 name) external onlyWriter {
        uint256 i = latestIndex[name];
        if (i == 0) revert Unknown();
        Entry storage e = _entries[i - 1];
        if (e.deprecated) revert BadEntry();
        e.deprecated = true;
        emit Deprecated(name, e.addr, i - 1);
    }

    function setWriter(address writer, bool allowed) external {
        if (msg.sender != admin) revert NotAdmin();
        isWriter[writer] = allowed;
        emit WriterSet(writer, allowed);
    }

    function transferAdmin(address next) external {
        if (msg.sender != admin) revert NotAdmin();
        pendingAdmin = next;
        emit RegistryAdminTransferStarted(admin, next);
    }

    function acceptAdmin() external {
        if (msg.sender != pendingAdmin || msg.sender == address(0)) revert NotAdmin();
        emit RegistryAdminTransferred(admin, msg.sender);
        admin = msg.sender;
        pendingAdmin = address(0);
    }

    // ---------------------------------------------------------------- reads

    /// @notice Newest address of `name`; reverts if unknown or retired.
    function addressOf(bytes32 name) external view returns (address) {
        uint256 i = latestIndex[name];
        if (i == 0 || _entries[i - 1].deprecated) revert Unknown();
        return _entries[i - 1].addr;
    }

    function latest(bytes32 name) external view returns (Entry memory) {
        uint256 i = latestIndex[name];
        if (i == 0) revert Unknown();
        return _entries[i - 1];
    }

    function entryAt(uint256 index) external view returns (Entry memory) {
        return _entries[index];
    }

    function entryOf(address addr) external view returns (Entry memory) {
        uint256 i = indexOfAddress[addr];
        if (i == 0) revert Unknown();
        return _entries[i - 1];
    }

    function entryCount() external view returns (uint256) {
        return _entries.length;
    }

    function nameCount() external view returns (uint256) {
        return _names.length;
    }

    /// @notice Every version of `name`, oldest first.
    function versionsOf(bytes32 name) external view returns (Entry[] memory out) {
        uint256[] storage v = _versions[name];
        out = new Entry[](v.length);
        for (uint256 i; i < v.length; ++i) out[i] = _entries[v[i]];
    }

    /// @notice Entries in insertion order, paginated. `liveOnly` skips deprecated ones.
    function list(uint256 offset, uint256 limit, bool liveOnly) external view returns (Entry[] memory out) {
        uint256 n = _entries.length;
        Entry[] memory buf = new Entry[](limit);
        uint256 k;
        for (uint256 i = offset; i < n && k < limit; ++i) {
            if (liveOnly && _entries[i].deprecated) continue;
            buf[k++] = _entries[i];
        }
        out = new Entry[](k);
        for (uint256 i; i < k; ++i) out[i] = buf[i];
    }

    /// @notice Live entries of one module.
    function listModule(uint8 module) external view returns (Entry[] memory out) {
        uint256 n = _entries.length;
        uint256 k;
        for (uint256 i; i < n; ++i) {
            if (_entries[i].module == module && !_entries[i].deprecated) ++k;
        }
        out = new Entry[](k);
        k = 0;
        for (uint256 i; i < n; ++i) {
            if (_entries[i].module == module && !_entries[i].deprecated) out[k++] = _entries[i];
        }
    }
}
