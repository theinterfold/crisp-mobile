import 'dart:typed_data';

import '../crisp_server.dart' show SlotHead;

/// One `InputCommitted` entry of a slot, as Aztec's public logs show it.
class SlotEntry {
  const SlotEntry({required this.index, required this.parentIndexPlusOne, required this.encryptedVoteHash, required this.ctCommitment});

  factory SlotEntry.fromJson(Map<String, dynamic> json) => SlotEntry(
        index: (json['index'] as num).toInt(),
        parentIndexPlusOne: (json['parentIndexPlusOne'] as num).toInt(),
        encryptedVoteHash: (json['encryptedVoteHash'] as String).toLowerCase(),
        ctCommitment: json['ctCommitment'] as String,
      );

  final int index;
  final int parentIndexPlusOne;

  /// `keccak256(ciphertext)`.
  final String encryptedVoteHash;

  /// The commitment the contract logged for the ciphertext: what its bytes must reproduce for the entry to count.
  final String ctCommitment;
}

/// Where a slot stands for its next input.
class SlotState {
  const SlotState({required this.head, required this.lastSeenPlusOne, this.headEntry});

  /// The entry the tally counts as the slot's head, with its bytes; `null` for a slot that holds nothing usable. The next input names it
  /// as its parent.
  final SlotHead? head;
  final SlotEntry? headEntry;

  /// Index + 1 of the slot's latest committed input, usable or not: the guard `CrispAztec.cast` carries (0 for a slot with none).
  final int lastSeenPlusOne;
}

/// The bytes of an entry that could decide the slot's head are in no source this phone can read, so the head is open. It is never guessed:
/// an input that names the wrong parent is committed and then dropped from the tally.
class SlotHeadUnavailable implements Exception {
  SlotHeadUnavailable(this.entry);
  final SlotEntry entry;

  String get message =>
      "This slot's input ${entry.index} is on Aztec, but its bytes are in no source this phone can read yet (the CRISP server's staged copy, "
      'its proven view, or this phone\'s own), so the slot\'s latest ballot is not known. Try again in a moment; the server reads Aztec once '
      'an epoch is proven, about one to two hours after the input.';

  @override
  String toString() => message;
}

int lastSeenOf(Iterable<SlotEntry> entries) => entries.fold(0, (latest, e) => e.index + 1 > latest ? e.index + 1 : latest);

/// The tally's head of a slot (`slotHeadIndex` of `@crisp-e3/sdk`): entries in tree order, each counting only if its parent is the head so far
/// and [isUsable] says its ciphertext reproduces the logged commitment. An entry that is not usable (a poisoned mask, for one) is skipped,
/// and so is everything that names it as its parent.
Future<int?> selectHeadIndex(List<SlotEntry> entries, Future<bool> Function(SlotEntry) isUsable) async {
  final ordered = [...entries]..sort((a, b) => a.index.compareTo(b.index));
  int? head;
  for (final entry in ordered) {
    final parent = entry.parentIndexPlusOne == 0 ? null : entry.parentIndexPlusOne - 1;
    if (parent != head) continue;
    if (!await isUsable(entry)) continue;
    head = entry.index;
  }
  return head;
}

/// The slot's head and guard. [bytesOf] reads an entry's ciphertext (already checked against its hash) or returns `null` when no source has
/// it; [commitmentOf] computes the commitment of those bytes. Throws [SlotHeadUnavailable] when an entry that could decide the head has no
/// bytes.
Future<SlotState> resolveSlotState(
  List<SlotEntry> entries, {
  required Future<Uint8List?> Function(SlotEntry) bytesOf,
  required Future<String> Function(Uint8List) commitmentOf,
}) async {
  final usable = <int, Uint8List>{};
  final index = await selectHeadIndex(entries, (entry) async {
    final bytes = await bytesOf(entry);
    if (bytes == null) throw SlotHeadUnavailable(entry);
    // Bytes that hash right but cannot be decoded as a ciphertext are an entry that does not count (the SDK's `reproducesCommitment` says
    // false), never an error that would block the slot for good.
    bool ok;
    try {
      ok = BigInt.parse(await commitmentOf(bytes)) == BigInt.parse(entry.ctCommitment);
    } catch (_) {
      ok = false;
    }
    if (ok) usable[entry.index] = bytes;
    return ok;
  });
  final lastSeen = lastSeenOf(entries);
  if (index == null) return SlotState(head: null, lastSeenPlusOne: lastSeen);
  return SlotState(head: SlotHead(usable[index]!, index), headEntry: entries.firstWhere((e) => e.index == index), lastSeenPlusOne: lastSeen);
}

/// What became of an input sent earlier once Aztec shows it: `unseen` (not in the logs yet), `head` (the tally's head of the slot),
/// `superseded` (a later input extends it through the chain of usable entries, so it still counts) or `dropped` (committed, but its parent was
/// not the end of the usable chain: the tally ignores it).
enum HeadStatus { head, superseded, dropped, unseen }

HeadStatus selectionOf(List<SlotEntry> entries, int? headIndex, {required String encryptedVoteHash, required int parentIndexPlusOne}) {
  final wanted = encryptedVoteHash.toLowerCase();
  final own = entries.where((e) => e.encryptedVoteHash == wanted && e.parentIndexPlusOne == parentIndexPlusOne).firstOrNull;
  if (own == null) return HeadStatus.unseen;
  if (headIndex == own.index) return HeadStatus.head;
  // The head's chain of parents: an input on it, below the head, still counts through what was built on it.
  final parents = {for (final e in entries) e.index: e.parentIndexPlusOne - 1};
  int? walk = headIndex;
  while (walk != null && walk >= 0 && walk != own.index) {
    walk = parents[walk];
  }
  return walk == own.index ? HeadStatus.superseded : HeadStatus.dropped;
}
