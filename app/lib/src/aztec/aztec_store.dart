import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../hex.dart';
import '../rust/api/crisp.dart';

/// The secrets of the Aztec account: three field elements (hex), kept in the OS keystore. The account is initializerless, so nothing is
/// deployed and nothing is paid; the keys only fix the address a registration's ZKPassport proof is bound to.
class AztecAccountKeys {
  const AztecAccountKeys({required this.secret, required this.salt, required this.signingKey});

  factory AztecAccountKeys.fromJson(Map<String, dynamic> json) =>
      AztecAccountKeys(secret: json['secret'] as String, salt: json['salt'] as String, signingKey: json['signingKey'] as String);

  final String secret;
  final String salt;
  final String signingKey;

  Map<String, dynamic> toJson() => {'secret': secret, 'salt': salt, 'signingKey': signingKey};
}

/// The directory of a network's files: the app's directory itself for the default (empty) namespace, where the testnet records have
/// always been, a subdirectory for any other.
Future<Directory> namespacedDirectory(Future<Directory> Function() base, String namespace) async {
  final dir = await base();
  if (namespace.isEmpty) return dir;
  return Directory('${dir.path}/$namespace').create(recursive: true);
}

/// A keystore entry name of a network: unchanged for the default (empty) namespace, prefixed for any other.
String namespacedKey(String namespace, String key) => namespace.isEmpty ? key : '${namespace}_$key';

class AztecSecrets {
  AztecSecrets({FlutterSecureStorage? storage, this.namespace = ''}) : _storage = storage ?? const FlutterSecureStorage();

  /// The network the keys belong to (`AztecPollConfig.storageNamespace`).
  final String namespace;
  final FlutterSecureStorage _storage;

  String get _account => namespacedKey(namespace, 'aztec_account_v1');
  String _slotName(BigInt e3Id) => namespacedKey(namespace, 'slot_key_v1_$e3Id');
  String _stagingName(BigInt e3Id) => namespacedKey(namespace, 'staging_used_v1_$e3Id');

  Future<AztecAccountKeys?> account() async {
    final stored = await _storage.read(key: _account);
    return stored == null ? null : AztecAccountKeys.fromJson(jsonDecode(stored) as Map<String, dynamic>);
  }

  Future<void> saveAccount(AztecAccountKeys keys) => _storage.write(key: _account, value: jsonEncode(keys.toJson()));

  /// The poll's slot: an EVM key made for one poll and kept in the keystore. It is registered in the poll's census (never linked to the
  /// Aztec account or the document) and signs the ballot. Lose the key and the registration cannot vote.
  Future<SlotKey?> slotKey(BigInt e3Id) async {
    final stored = await _storage.read(key: _slotName(e3Id));
    if (stored == null) return null;
    final bytes = fromHex(stored);
    return SlotKey(bytes, await voterAddress(privateKey: bytes));
  }

  /// Makes and stores the poll's key before anything is registered with it, so a crash cannot orphan a registration.
  Future<SlotKey> slotKeyOrCreate(BigInt e3Id) async {
    final existing = await slotKey(e3Id);
    if (existing != null) return existing;
    final key = await generateVoterKey();
    await _storage.write(key: _slotName(e3Id), value: toHex(key.privateKey));
    return SlotKey(key.privateKey, key.address);
  }
}

extension StagingCounters on AztecSecrets {
  /// How many staging passes this phone has used for the poll, as kept NEXT TO the slot key. The poll memory file (`aztec-polls.json`) holds
  /// the same count, but it is restored apart from the keystore (the OS backs up a file and a keystore entry on its own terms): a slot key
  /// that comes back without its counter would stage with spent passes and be refused ("already used") until it had walked past them.
  Future<int> stagingUsed(BigInt e3Id) async => parseStagingUsed(await _storage.read(key: _stagingName(e3Id)));

  /// Keeps [used] as the count of passes used, never lowering it.
  Future<void> raiseStagingUsed(BigInt e3Id, int used) async {
    if (await stagingUsed(e3Id) >= used) return;
    await _storage.write(key: _stagingName(e3Id), value: '$used');
  }
}

/// A counter read back from the keystore: anything that is not a non-negative integer counts as none (the poll memory file still has it).
int parseStagingUsed(String? stored) {
  final used = stored == null ? null : int.tryParse(stored);
  return used == null || used < 0 ? 0 : used;
}

/// The passes used for a poll, from the two places that keep the count (the poll memory file and the keystore): the larger, because
/// whichever was restored without the other is the older.
int combineStagingUsed(int inMemoryFile, int inKeystore) => inMemoryFile > inKeystore ? inMemoryFile : inKeystore;

class SlotKey {
  SlotKey(this.privateKey, this.address);
  final Uint8List privateKey;

  /// `0x` + 40 lowercase hex digits.
  final String address;

  String get privateKeyHex => '0x${toHex(privateKey)}';
}

/// How a ballot the Aztec node accepted ended: `pending` until a receipt says otherwise.
enum VoteOutcome { pending, included, failed }

/// One ballot this phone sent, by its transaction hash. The outcome is kept per transaction, so ballots confirmed out of order never
/// restore a failed one.
class VoteRecord {
  VoteRecord(this.tx, this.at, this.option, [this.outcome = VoteOutcome.pending]);

  factory VoteRecord.fromJson(Map<String, dynamic> json) => VoteRecord(
        json['tx'] as String,
        json['at'] as int,
        json['option'] as int,
        VoteOutcome.values.byName(json['outcome'] as String? ?? 'pending'),
      );

  final String tx;
  final int at;
  final int option;
  VoteOutcome outcome;

  Map<String, dynamic> toJson() => {'tx': tx, 'at': at, 'option': option, 'outcome': outcome.name};
}

/// One mask this phone sent, by its transaction hash: an empty ballot staged for [slot] (the phone's own, or another voter's). Kept apart
/// from the votes, so a mask never touches the phone's current vote. The outcome is kept per transaction, as for a vote.
class MaskRecord {
  MaskRecord(this.tx, this.at, this.slot, [this.outcome = VoteOutcome.pending]);

  factory MaskRecord.fromJson(Map<String, dynamic> json) => MaskRecord(
        json['tx'] as String,
        json['at'] as int,
        json['slot'] as String,
        VoteOutcome.values.byName(json['outcome'] as String? ?? 'pending'),
      );

  final String tx;
  final int at;

  /// The slot the mask was added to.
  final String slot;
  VoteOutcome outcome;

  Map<String, dynamic> toJson() => {'tx': tx, 'at': at, 'slot': slot, 'outcome': outcome.name};
}

/// What this phone remembers about its part of a poll. Never the option chosen on a server: only here, so the app can say "you voted".
class PollMemory {
  PollMemory({
    this.registrationTx,
    this.registeredAt,
    this.voteTx,
    this.votedAt,
    this.option,
    this.stagingUsed = 0,
    Map<String, String>? ciphertexts,
    List<VoteRecord>? votes,
    List<MaskRecord>? masks,
  })  : ciphertexts = ciphertexts ?? {},
        votes = votes ?? [],
        masks = masks ?? [];

  factory PollMemory.fromJson(Map<String, dynamic> json) => PollMemory(
        registrationTx: json['registration_tx'] as String?,
        registeredAt: json['registered_at'] as int?,
        voteTx: json['vote_tx'] as String?,
        votedAt: json['voted_at'] as int?,
        option: json['option'] as int?,
        stagingUsed: json['staging_used'] as int? ?? 0,
        ciphertexts: (json['ciphertexts'] as Map<String, dynamic>? ?? {}).cast<String, String>(),
        votes: [for (final vote in (json['votes'] as List<dynamic>? ?? const [])) VoteRecord.fromJson(vote as Map<String, dynamic>)],
        masks: [for (final mask in (json['masks'] as List<dynamic>? ?? const [])) MaskRecord.fromJson(mask as Map<String, dynamic>)],
      );

  String? registrationTx;
  int? registeredAt;
  /// The current vote: the latest ballot whose outcome is not `failed`.
  String? voteTx;
  int? votedAt;
  int? option;

  /// Every ballot sent, oldest first, each with its own outcome.
  final List<VoteRecord> votes;

  /// Ballots the node accepted and no receipt has settled yet.
  List<VoteRecord> get pendingVotes => [for (final vote in votes) if (vote.outcome == VoteOutcome.pending) vote];

  /// Notes a ballot the node accepted, and makes it the current vote. A vote from before the records (a bare `voteTx`) becomes the first one.
  void recordVote(String tx, int at, int chosen) {
    final earlier = voteTx;
    if (earlier != null && !votes.any((vote) => vote.tx == earlier)) votes.add(VoteRecord(earlier, votedAt ?? at, option ?? chosen, VoteOutcome.included));
    votes.add(VoteRecord(tx, at, chosen));
    voteTx = tx;
    votedAt = at;
    option = chosen;
  }

  /// Settles one ballot. A failed one is never the current vote again: the current vote becomes the latest ballot that did not fail, or none.
  void settleVote(String tx, VoteOutcome outcome) {
    for (final vote in votes) {
      if (vote.tx == tx) vote.outcome = outcome;
    }
    final current = votes.lastWhere((vote) => vote.outcome != VoteOutcome.failed, orElse: () => VoteRecord('', 0, 0, VoteOutcome.failed));
    final none = current.outcome == VoteOutcome.failed;
    voteTx = none ? null : current.tx;
    votedAt = none ? null : current.at;
    option = none ? null : current.option;
  }

  /// Every mask sent, oldest first, each with its own outcome.
  final List<MaskRecord> masks;

  /// Masks the node accepted and no receipt has settled yet.
  List<MaskRecord> get pendingMasks => [for (final mask in masks) if (mask.outcome == VoteOutcome.pending) mask];

  /// The latest mask whose outcome is not `failed`, or none.
  MaskRecord? get lastMask => masks.where((mask) => mask.outcome != VoteOutcome.failed).lastOrNull;

  /// The transactions of every vote and mask no receipt has settled yet.
  List<String> get pendingBallots => [for (final vote in pendingVotes) vote.tx, for (final mask in pendingMasks) mask.tx];

  bool hasMask(String tx) => masks.any((mask) => mask.tx == tx);

  /// Whether a vote or a mask with this transaction hash is recorded: a resumed action records its ballot once.
  bool hasBallot(String tx) => hasMask(tx) || votes.any((vote) => vote.tx == tx);

  /// Notes a mask the node accepted. The current vote is not touched.
  void recordMask(String tx, int at, String slot) => masks.add(MaskRecord(tx, at, slot));

  /// Settles one mask: only its own record changes, a failed one is rolled back and nothing else is.
  void settleMask(String tx, VoteOutcome outcome) {
    for (final mask in masks) {
      if (mask.tx == tx) mask.outcome = outcome;
    }
  }

  /// Staging passes this phone has taken for the poll. Each pass is accepted once by the server under its counter, so the counter is
  /// consumed before staging: a refused or lost staging used its counter.
  int stagingUsed;

  /// The ciphertexts this phone staged, by `keccak256`, so a re-vote extends the slot's head straight away.
  final Map<String, String> ciphertexts;

  Map<String, dynamic> toJson() => {
        'registration_tx': registrationTx,
        'registered_at': registeredAt,
        'vote_tx': voteTx,
        'masks': [for (final mask in masks) mask.toJson()],
        'voted_at': votedAt,
        'option': option,
        'staging_used': stagingUsed,
        'ciphertexts': ciphertexts,
        'votes': [for (final vote in votes) vote.toJson()],
      };
}

/// One JSON file in the app's private storage: [PollMemory] of every poll, by e3 id.
class PollMemoryStore {
  PollMemoryStore({Future<Directory> Function()? directory, String namespace = ''})
      : _directory = (() => namespacedDirectory(directory ?? getApplicationSupportDirectory, namespace));

  final Future<Directory> Function() _directory;

  Future<File> _file() async {
    final dir = await _directory();
    return File('${dir.path}/aztec-polls.json');
  }

  Future<Map<String, dynamic>> _readAll() async {
    final file = await _file();
    if (!await file.exists()) return {};
    return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
  }

  Future<PollMemory> read(BigInt e3Id) => _queued(() async {
        final json = (await _readAll())['$e3Id'];
        return json == null ? PollMemory() : PollMemory.fromJson(json as Map<String, dynamic>);
      });

  /// Reads the poll's memory, lets [change] edit it and writes it back, one at a time: confirmations of several ballots and a new vote
  /// each change the same file.
  Future<void> update(BigInt e3Id, void Function(PollMemory memory) change) => _queued<void>(() async {
        final all = await _readAll();
        final json = all['$e3Id'];
        final memory = json == null ? PollMemory() : PollMemory.fromJson(json as Map<String, dynamic>);
        change(memory);
        all['$e3Id'] = memory.toJson();
        await (await _file()).writeAsString(jsonEncode(all), flush: true);
      });

  Future<void> _tail = Future.value();

  Future<T> _queued<T>(Future<T> Function() job) {
    final done = _tail.then((_) => job());
    _tail = done.then((_) {}, onError: (Object _) {});
    return done;
  }
}
