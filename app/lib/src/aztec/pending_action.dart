import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'aztec_store.dart' show namespacedDirectory, namespacedKey;

/// What the phone was doing when the app was stopped, so that the next start picks the action up where it stopped instead of from zero.
///
/// An action (a vote, a mask, a registration, the diagnostic transaction) is a chain of steps that each cost minutes or something that
/// cannot be redone (a staging pass is spent once per ballot). Each step that finishes is written down here before the next begins:
///
/// ```text
/// vote / mask   started ─► proved ─► staging ─► staged ─► txProven ─► sent ─► (receipt) ─► forgotten
///                          proofs    pass #n    attestation  tx + hash     node accepted
/// registration  started ─► proved ─► txProven ─► sent ─► (receipt) ─► forgotten
///                          ZKPassport proof
/// ```
///
/// What is public (a ciphertext, an attestation, a transaction and its hash) is kept in [PendingActionStore]. What must stay secret (the
/// option voted for, the ballot's proofs before the transaction is sent, the ZKPassport proof) is kept in the platform keystore
/// ([PendingSecrets]). Both are deleted once the transaction's receipt says included or failed.
enum PendingKind { vote, mask, registration, diagnostic }

enum PendingPhase {
  /// Nothing durable yet.
  started,

  /// Cast: the ballot's proofs are made and kept. Registration: the ZKPassport proof arrived and is kept.
  proved,

  /// Cast: the staging pass [PendingAction.stagingCounter] is being spent for this ballot (its request may or may not have reached the server).
  staging,

  /// Cast: the server's attestation of the ciphertext is kept.
  staged,

  /// The Aztec transaction is proven and kept with its hash, before it is sent.
  txProven,

  /// The node accepted the transaction ([PendingAction.txHash]); only its receipt is awaited.
  sent,
}

/// What a start of the app does next with an unfinished cast.
enum CastResume {
  /// Nothing durable to continue from: encrypt and prove again (no staging pass was spent).
  fresh,

  /// The proofs are kept and no pass was spent: stage with the next counter.
  stage,

  /// The attestation is missing or about to expire. With a saved counter and no attestation the pass may not have reached the server: it is
  /// tried once more. With an expired attestation the pass is spent (the server refuses any second use of a tag): the next counter is used.
  restage,

  /// The attestation is kept and valid: make the Aztec transaction from the kept proofs.
  cast,

  /// The Aztec transaction was proven: send it again if the node does not know it and it is still valid, otherwise prove it again.
  sendProven,

  /// The node accepted the transaction: only wait for its receipt.
  confirm,
}

/// How long before its expiry an attestation is treated as expired: the transaction still has to be proven and included.
const attestationMargin = Duration(minutes: 10);

/// Whether the CRISP server refused a staging request because its pass tag was used before (`TAG_USED`, "The staging pass was already
/// used"). The server refuses any second use of a tag, whatever the bytes. That is "spent", not a failure: the ballot takes the next counter.
bool isTagUsed(String message) => message.toLowerCase().contains('staging pass was already used');

/// A kept fee ticket is reused only while it has at least this long to live (proving takes a minute or two; the transaction expires with it).
const ticketMargin = Duration(seconds: 60);

/// The chain refused a transaction because its fee ticket was already spent (the ticket's nullifier exists): the kept ticket is dropped and the
/// next attempt asks the server anew.
bool isTicketSpent(String message) => RegExp('existing nullifier', caseSensitive: false).hasMatch(message);

/// How many times a ballot is made again, in all, when it keeps losing the race for its slot.
const lostRaceAttempts = 3;

/// What the voter is told when every attempt lost the race for the slot.
const lostRaceGiveUp =
    'Other inputs kept landing on this slot first, so the ballot was never the slot\'s latest and was not counted. Nothing of yours changed on-chain; try again in a few minutes.';

/// Whether a transaction that failed lost the race for its slot: `CrispAztec` refuses an input whose parent is not the slot's current head
/// ("parent is not the slot head") instead of committing one the tally would drop. A transaction the node dropped, or that was mined and
/// reverted (`confirm` in the engine reports "The transaction reverted: …", often without the reason), does not say why, so it counts only
/// when the head has moved since the ballot was made ([headMoved]).
bool isLostRace(String? reason, {required bool headMoved}) {
  final text = (reason ?? '').toLowerCase();
  if (text.contains('parent is not the slot head') || text.contains('last seen input is not the slot head')) return true;
  return headMoved && (text.contains('dropped') || text.contains('reverted'));
}

/// The counter after [spent]: never one this phone already counted as used.
int nextStagingCounter(int spent, int usedByPhone) => spent + 1 > usedByPhone ? spent + 1 : usedByPhone;

class PendingAction {
  PendingAction({
    required this.kind,
    required this.key,
    String? id,
    String? secretKey,
    this.phase = PendingPhase.started,
    int? startedAt,
    this.slot,
    this.ciphertext,
    this.ctCommitment,
    this.parentIndexPlusOne,
    this.lastSeenPlusOne,
    this.stagingCounter,
    List<int>? spentPasses,
    this.attestation,
    this.txHash,
    this.txExpiresAt,
    this.proofRequestedAt,
  })  : id = id ?? _newId(),
        secretKey = secretKey ?? key,
        spentPasses = spentPasses ?? [],
        startedAt = startedAt ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;

  factory PendingAction.fromJson(Map<String, dynamic> json) => PendingAction(
        kind: PendingKind.values.byName(json['kind'] as String),
        key: json['key'] as String,
        // A record written before actions had an id: its own fields name it, the same way every time it is read.
        id: json['id'] as String? ?? 'legacy:${json['kind']}:${json['started_at']}:${json['ciphertext']}',
        secretKey: json['secret_key'] as String?,
        phase: PendingPhase.values.byName(json['phase'] as String),
        startedAt: json['started_at'] as int?,
        slot: json['slot'] as String?,
        ciphertext: json['ciphertext'] as String?,
        ctCommitment: json['ct_commitment'] as String?,
        parentIndexPlusOne: json['parent_index_plus_one'] as int?,
        lastSeenPlusOne: json['last_seen_plus_one'] as int?,
        stagingCounter: json['staging_counter'] as int?,
        spentPasses: [for (final counter in (json['spent_passes'] as List<dynamic>? ?? const [])) counter as int],
        attestation: (json['attestation'] as Map<String, dynamic>?),
        txHash: json['tx_hash'] as String?,
        txExpiresAt: json['tx_expires_at'] as int?,
        proofRequestedAt: json['proof_requested_at'] as int?,
      );

  static String _newId() {
    final random = Random.secure();
    return [for (var i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
  }

  final PendingKind kind;

  /// The poll's e3 id, or `diagnostic`: one unfinished action per key.
  final String key;

  /// Names this action for good: a checkpoint, a receipt or a discard is applied to the record only while the record still has this id, so
  /// what belongs to one action never lands in a later action of the same poll.
  final String id;

  /// Where this action's secrets are in the keystore (see [PendingActions.save]): the record always names its own, so replacing the record
  /// of one action by another's never leaves the old record without its secrets.
  String secretKey;
  PendingPhase phase;

  /// Unix seconds.
  final int startedAt;

  /// Cast: the slot written (the phone's own for a vote, the masked registrant's for a mask), the ciphertext (`0x` hex) and its commitment,
  /// and the parent the ballot names. All of it is public once the ballot is sent.
  String? slot;
  String? ciphertext;
  String? ctCommitment;
  int? parentIndexPlusOne;

  /// Cast: the slot's latest committed input (index + 1) when the ballot was made, the guard `CrispAztec.cast` carries. Null in a record
  /// written before the guard existed: such a ballot is made again.
  int? lastSeenPlusOne;

  /// Cast: the staging pass counter this ballot is using. Set before the staging request, so a restart knows which tag may have reached the
  /// server. The server refuses any second use of a tag: a restart tries it once more only when no attestation was saved, and takes the next
  /// counter when the tag turns out spent or its attestation expired (see [spentPasses]).
  int? stagingCounter;

  /// Cast: the counters this ballot spent without casting anything with them (an attestation that expired, a pass the server already had).
  final List<int> spentPasses;

  /// Cast: the server's attestation, as the engine returned it (`inputId`, `encryptedVoteHash`, `expiresAt`, `signature`, `signer`).
  Map<String, dynamic>? attestation;

  /// The proven transaction's hash and its include-by time (unix seconds), written before the transaction is sent.
  String? txHash;
  int? txExpiresAt;

  /// Registration: when the ZKPassport request was made (unix seconds). The proof is generated after that, so the proof's own date (the one
  /// the contract checks) is never earlier: the age counted from here is never too small, however late the proof was delivered.
  int? proofRequestedAt;

  bool get isCast => kind == PendingKind.vote || kind == PendingKind.mask;

  /// The attestation's expiry, unix seconds.
  int? get attestationExpiresAt {
    final value = attestation?['expiresAt'];
    return value == null ? null : int.tryParse('$value');
  }

  /// Where an unfinished cast continues. [nowSeconds] is unix seconds.
  CastResume castResume(int nowSeconds) {
    switch (phase) {
      case PendingPhase.started:
        return CastResume.fresh;
      case PendingPhase.proved:
        return CastResume.stage;
      case PendingPhase.staging:
        return CastResume.restage;
      case PendingPhase.staged:
        final expires = attestationExpiresAt;
        if (attestation == null || expires == null || expires - nowSeconds < attestationMargin.inSeconds) return CastResume.restage;
        return CastResume.cast;
      case PendingPhase.txProven:
        return CastResume.sendProven;
      case PendingPhase.sent:
        return CastResume.confirm;
    }
  }

  /// Registration: whether the kept ZKPassport proof can still be sent. The contract accepts a proof for [validitySeconds] after it was made;
  /// the age is counted from the request ([proofRequestedAt]), which is never later than the proof's date, so a proof that arrived late
  /// (the app was in the background) is not taken for a younger one.
  bool registrationProofUsable(int nowSeconds, int validitySeconds, {int marginSeconds = 120}) {
    final requested = proofRequestedAt;
    return requested != null && nowSeconds - requested + marginSeconds < validitySeconds;
  }

  /// Whether [other] is the same action: the record a caller read earlier is still the one on disk, not a later action of the same poll.
  bool isSame(PendingAction other) => kind == other.kind && id == other.id;

  /// The ballot spends staging pass [counter]. The counter is part of the record before staging starts.
  void beginStaging(int counter) {
    stagingCounter = counter;
    attestation = null;
    phase = PendingPhase.staging;
  }

  /// The pass [stagingCounter] is spent without a ballot cast with it: the ballot takes [next] and stages again. The caller writes the record.
  void abandonPass(int next) {
    final spent = stagingCounter;
    if (spent != null && !spentPasses.contains(spent)) spentPasses.add(spent);
    beginStaging(next);
  }

  void stagedWith(Map<String, dynamic> served) {
    attestation = served;
    phase = PendingPhase.staged;
  }

  /// The transaction is proven: its hash is written before it is sent.
  void txProvenWith(String hash, int expiresAt) {
    txHash = hash;
    txExpiresAt = expiresAt;
    phase = PendingPhase.txProven;
  }

  void sentTx(String hash) {
    txHash = hash;
    phase = PendingPhase.sent;
  }

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'key': key,
        'id': id,
        'secret_key': secretKey,
        'phase': phase.name,
        'started_at': startedAt,
        'slot': slot,
        'ciphertext': ciphertext,
        'ct_commitment': ctCommitment,
        'parent_index_plus_one': parentIndexPlusOne,
        'last_seen_plus_one': lastSeenPlusOne,
        'staging_counter': stagingCounter,
        'spent_passes': spentPasses,
        'attestation': attestation,
        'tx_hash': txHash,
        'tx_expires_at': txExpiresAt,
        'proof_requested_at': proofRequestedAt,
      };
}

/// The secret part of a pending action: JSON in the platform keystore (iOS Keychain, Android Keystore), by [PendingAction.key]. Nothing of it
/// is written to a plain file.
abstract class PendingSecrets {
  Future<Map<String, dynamic>?> read(String key);
  Future<void> write(String key, Map<String, dynamic> secrets);
  Future<void> delete(String key);
}

class KeystorePendingSecrets implements PendingSecrets {
  // After the first unlock: a background action saves its proofs while the phone is locked, which the default accessibility refuses.
  KeystorePendingSecrets({FlutterSecureStorage? storage, this.namespace = ''})
      : _storage = storage ?? const FlutterSecureStorage(iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device));

  /// The network the secrets belong to (`AztecPollConfig.storageNamespace`); empty keeps the names testnet always had.
  final String namespace;
  final FlutterSecureStorage _storage;

  String _name(String key) => namespacedKey(namespace, 'pending_secret_v1_$key');

  @override
  Future<Map<String, dynamic>?> read(String key) async {
    final stored = await _storage.read(key: _name(key));
    return stored == null ? null : jsonDecode(stored) as Map<String, dynamic>;
  }

  @override
  Future<void> write(String key, Map<String, dynamic> secrets) => _storage.write(key: _name(key), value: jsonEncode(secrets));

  @override
  Future<void> delete(String key) => _storage.delete(key: _name(key));
}

/// The public part of the pending actions: one JSON file in the app's private storage, and the proven transaction of each in a file of its own
/// (a ClientIVC proof is big). Writes are queued and the file is replaced atomically, so a stop in the middle of one leaves the old record.
class PendingActionStore {
  PendingActionStore({Future<Directory> Function()? directory, String namespace = ''})
      : _directory = (() => namespacedDirectory(directory ?? getApplicationSupportDirectory, namespace));

  final Future<Directory> Function() _directory;

  Future<File> _file(String name) async => File('${(await _directory()).path}/$name');

  Future<Map<String, dynamic>> _readAll() async {
    final file = await _file('aztec-pending.json');
    if (!await file.exists()) return {};
    try {
      return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    } on FormatException {
      return {}; // a torn file: nothing durable
    }
  }

  Future<void> _writeAll(Map<String, dynamic> all) async {
    final file = await _file('aztec-pending.json');
    final next = await _file('aztec-pending.json.tmp');
    await next.writeAsString(jsonEncode(all), flush: true);
    await next.rename(file.path);
  }

  Future<PendingAction?> read(String key) => _queued(() async {
        final json = (await _readAll())[key];
        return json == null ? null : PendingAction.fromJson(json as Map<String, dynamic>);
      });

  /// Every record. Also removes the transaction files left by an action whose record is gone.
  Future<List<PendingAction>> all() => _queued(() async {
        final all = await _readAll();
        await _sweepTxFiles(all);
        return [for (final json in all.values) PendingAction.fromJson(json as Map<String, dynamic>)];
      });

  /// Moves the record to "sent" ([PendingAction.sentTx]) when it is still [action]'s. Writes nothing when the record is gone (a receipt
  /// settled the action meanwhile) or belongs to a later action: a settled checkpoint is never made again.
  Future<bool> markSent(PendingAction action, String hash) => _queued<bool>(() async {
        final all = await _readAll();
        final json = all[action.key];
        if (json == null) return false;
        final onDisk = PendingAction.fromJson(json as Map<String, dynamic>);
        if (!onDisk.isSame(action)) return false;
        onDisk.sentTx(hash);
        all[action.key] = onDisk.toJson();
        await _writeAll(all);
        return true;
      });

  Future<void> write(PendingAction action) => _queued<void>(() async {
        final all = await _readAll();
        all[action.key] = action.toJson();
        await _writeAll(all);
      });

  /// Reads the record, lets [change] edit it and writes it back. Does nothing when there is none, or when [where] is given and refuses the
  /// record (it belongs to another action than the caller's).
  Future<PendingAction?> update(String key, void Function(PendingAction action) change, {bool Function(PendingAction action)? where}) => _queued(() async {
        final all = await _readAll();
        final json = all[key];
        if (json == null) return null;
        final action = PendingAction.fromJson(json as Map<String, dynamic>);
        if (where != null && !where(action)) return null;
        change(action);
        all[key] = action.toJson();
        await _writeAll(all);
        return action;
      });

  /// Forgets the record and its transaction. The caller deletes the secrets.
  ///
  /// With [unlessChanged], nothing is deleted unless the record on disk is still [unlessChanged] (the same action), so a follower that
  /// settled an action never removes the later action of the same poll. Returns whether the record was deleted.
  ///
  /// The record goes first: a stop after that leaves a transaction file that [all] removes, never a record without its transaction.
  Future<bool> delete(String key, {PendingAction? unlessChanged}) => _queued<bool>(() async {
        final all = await _readAll();
        final current = all[key];
        if (unlessChanged != null && current != null) {
          final onDisk = PendingAction.fromJson(current as Map<String, dynamic>);
          if (!onDisk.isSame(unlessChanged) || onDisk.txHash != unlessChanged.txHash) return false;
        }
        if (all.remove(key) != null) await _writeAll(all);
        await _deleteTxFiles(key);
        return true;
      });

  Future<void> _deleteTxFiles(String key) async {
    for (final name in ['aztec-pending-tx-$key.b64', 'aztec-pending-tx-$key.b64.tmp']) {
      final file = await _file(name);
      if (await file.exists()) await file.delete();
    }
  }

  /// Removes the transaction files no record names (a stop between removing a record and its file).
  Future<void> _sweepTxFiles(Map<String, dynamic> all) async {
    final directory = await _directory();
    if (!await directory.exists()) return;
    await for (final entry in directory.list()) {
      final name = entry.uri.pathSegments.last;
      if (entry is! File || !name.startsWith('aztec-pending-tx-')) continue;
      final key = name.substring('aztec-pending-tx-'.length).replaceFirst(RegExp(r'\.b64(\.tmp)?$'), '');
      if (!all.containsKey(key)) await entry.delete();
    }
  }

  /// The proven transaction (base64 of `Tx.toBuffer()`), written before it is sent.
  Future<void> writeTx(String key, String base64Tx) => _queued<void>(() => _writeTxFile(key, base64Tx));

  Future<void> _writeTxFile(String key, String base64Tx) async {
    final file = await _file('aztec-pending-tx-$key.b64');
    final next = await _file('aztec-pending-tx-$key.b64.tmp');
    await next.writeAsString(base64Tx, flush: true);
    await next.rename(file.path);
  }

  /// Saves the proven transaction of [action] and moves its record to "transaction proven": the bytes and the hash in one storage operation,
  /// and only while the record on disk is still [action]'s. A checkpoint of an action that no longer owns the record (a later action replaced
  /// it, or a receipt settled it) writes nothing, not the transaction file either, and returns false.
  Future<bool> checkpointTx(PendingAction action, String base64Tx, String hash, int expiresAt) => _queued<bool>(() async {
        final all = await _readAll();
        final json = all[action.key];
        if (json == null) return false;
        final onDisk = PendingAction.fromJson(json as Map<String, dynamic>);
        if (!onDisk.isSame(action)) return false;
        await _writeTxFile(action.key, base64Tx);
        onDisk.txProvenWith(hash, expiresAt);
        all[action.key] = onDisk.toJson();
        await _writeAll(all);
        return true;
      });

  Future<String?> readTx(String key) => _queued(() async {
        final file = await _file('aztec-pending-tx-$key.b64');
        return await file.exists() ? file.readAsString() : null;
      });

  Future<void> _tail = Future.value();

  Future<T> _queued<T>(Future<T> Function() job) {
    final done = _tail.then((_) => job());
    _tail = done.then((_) {}, onError: (Object _) {});
    return done;
  }
}

/// Both halves of the pending actions, for the flows.
class PendingActions {
  PendingActions({PendingActionStore? store, PendingSecrets? secrets, String namespace = ''})
      : store = store ?? PendingActionStore(namespace: namespace),
        secrets = secrets ?? KeystorePendingSecrets(namespace: namespace);

  final PendingActionStore store;
  final PendingSecrets secrets;

  Future<void> _tail = Future.value();

  /// Runs [body] after every earlier exclusive job: the secrets and the record of an action are written or removed together, so a follower
  /// that settles one action cannot delete the secrets a new action of the same poll just wrote.
  Future<T> exclusive<T>(Future<T> Function() body) {
    final done = _tail.then((_) => body());
    _tail = done.then((_) {}, onError: (Object _) {});
    return done;
  }

  /// Keeps the secrets, then the record that says they exist: a stop in between leaves nothing to resume from.
  ///
  /// A record names its own secrets ([PendingAction.secretKey]), and the new action's secrets go to the other of the poll's two names, so
  /// the record being replaced is never without its secrets: the new secrets are written first, the new record is published naming them, and
  /// only then are the old secrets removed. A stop before the record is published leaves the old record and its secrets, and secrets no
  /// record names (removed by [reconcile]); a stop after leaves old secrets no record names (removed by [reconcile]).
  Future<void> save(String key, Map<String, dynamic> secretsJson, PendingAction action) => exclusive(() async {
        final old = await store.read(key);
        final names = secretNames(key);
        if (old == null || old.id != action.id) {
          action.secretKey = old != null && old.secretKey == names[0] ? names[1] : names[0];
        } else {
          action.secretKey = old.secretKey;
        }
        await secrets.write(action.secretKey, secretsJson);
        await store.write(action);
        if (old != null && old.secretKey != action.secretKey) await secrets.delete(old.secretKey);
      });

  /// The two names an action of [key] keeps its secrets under, one at a time.
  static List<String> secretNames(String key) => [key, '$key.next'];

  /// The secrets [action] kept, or `null`.
  Future<Map<String, dynamic>?> readSecrets(PendingAction action) => secrets.read(action.secretKey);

  /// Forgets everything of the action: the record and the kept transaction first, then the secrets. A stop in between leaves secrets without
  /// a record (removed by [reconcile]); the other order would leave a record whose option is gone, which cannot be told from a lost vote.
  Future<void> forget(String key) => exclusive(() async {
        await store.delete(key);
        for (final name in secretNames(key)) {
          await secrets.delete(name);
        }
      });

  /// Forgets [action] when the record on disk is still it: a receipt settled it, and a later action of the poll is left alone. Returns
  /// whether it was forgotten.
  Future<bool> settle(PendingAction action) => exclusive(() async {
        if (!await store.delete(action.key, unlessChanged: action)) return false;
        await secrets.delete(action.secretKey);
        return true;
      });

  /// Removes secrets that no record names (a stop between the two deletions of [forget], or an interrupted [save]).
  Future<void> reconcile(String key) => exclusive(() async {
        final record = await store.read(key);
        for (final name in secretNames(key)) {
          if (record?.secretKey == name) continue;
          if (await secrets.read(name) != null) await secrets.delete(name);
        }
      });
}

/// One proof of a ballot as the contract takes it: the verification key, the proof and the public inputs, as field strings.
class ProofFields {
  const ProofFields({required this.vk, required this.proof, required this.publicInputs});

  factory ProofFields.fromJson(Map<String, dynamic> json) => ProofFields(
        vk: List<String>.from(json['vk'] as List),
        proof: List<String>.from(json['proof'] as List),
        publicInputs: List<String>.from(json['public_inputs'] as List),
      );

  final List<String> vk;
  final List<String> proof;
  final List<String> publicInputs;

  Map<String, dynamic> toJson() => {'vk': vk, 'proof': proof, 'public_inputs': publicInputs};
}

/// The two base proofs of a ballot (the encryption and the ballot circuit). They are the most expensive part of a cast to make and stay
/// private until the transaction that carries them is sent, so they are kept in the keystore, never in a plain file.
class BallotProofs {
  const BallotProofs({required this.encryption, required this.ballot});

  factory BallotProofs.fromJson(Map<String, dynamic> json) => BallotProofs(
        encryption: ProofFields.fromJson(json['encryption'] as Map<String, dynamic>),
        ballot: ProofFields.fromJson(json['ballot'] as Map<String, dynamic>),
      );

  final ProofFields encryption;
  final ProofFields ballot;

  Map<String, dynamic> toJson() => {'encryption': encryption.toJson(), 'ballot': ballot.toJson()};

  /// The census root the ballot proof was made against (its fifth public input), a field in hex.
  String? get censusRoot => ballot.publicInputs.length > 4 ? ballot.publicInputs[4] : null;
}

/// What a vote or a mask keeps in the keystore: the option voted for (null for a mask) and the base proofs.
class CastSecrets {
  const CastSecrets({required this.option, required this.proofs});

  factory CastSecrets.fromJson(Map<String, dynamic> json) =>
      CastSecrets(option: json['option'] as int?, proofs: BallotProofs.fromJson(json['proofs'] as Map<String, dynamic>));

  final int? option;
  final BallotProofs proofs;

  Map<String, dynamic> toJson() => {'option': option, 'proofs': proofs.toJson()};
}
