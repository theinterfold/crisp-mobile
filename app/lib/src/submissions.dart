import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// A ballot this device sent, kept so the app can follow it after a restart. Masks are
/// indistinguishable from votes on the server, so only the voter's device knows which option it chose.
class Submission {
  Submission({
    required this.e3Id,
    required this.option,
    required this.jobId,
    required this.slot,
    required this.commitment,
    required this.ciphertextHash,
    required this.parentIndexPlusOne,
    required this.sentAt,
    this.txHash,
    this.publishTxHash,
  });

  factory Submission.fromJson(Map<String, dynamic> json) => Submission(
        e3Id: json['e3_id'] as String,
        option: json['option'] as int,
        jobId: json['job_id'] as String?,
        slot: json['slot'] as String,
        commitment: json['commitment'] as String,
        ciphertextHash: json['ciphertext_hash'] as String,
        parentIndexPlusOne: json['parent_index_plus_one'] as int,
        sentAt: json['sent_at'] as int,
        txHash: json['tx_hash'] as String?,
        publishTxHash: json['publish_tx_hash'] as String?,
      );

  final String e3Id;
  final int option;
  final String? jobId;
  final String slot;
  final String commitment;
  final String ciphertextHash;
  final int parentIndexPlusOne;
  final int sentAt;
  /// The `finalizeInput` transaction once the data-availability receipt is recorded; before that, the latest hash the server reported.
  String? txHash;

  /// The `publishInput` transaction: the one whose HonkVerifier call verifies the ballot proof on chain.
  String? publishTxHash;

  Map<String, dynamic> toJson() => {
        'e3_id': e3Id,
        'option': option,
        'job_id': jobId,
        'slot': slot,
        'commitment': commitment,
        'ciphertext_hash': ciphertextHash,
        'parent_index_plus_one': parentIndexPlusOne,
        'sent_at': sentAt,
        'tx_hash': txHash,
        'publish_tx_hash': publishTxHash,
      };
}

/// One JSON file in the app's private storage: the last submission of each round.
class SubmissionStore {
  Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/submissions.json');
  }

  Future<Map<String, dynamic>> _readAll() async {
    final file = await _file();
    if (!await file.exists()) return {};
    return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
  }

  Future<Submission?> read(String e3Id) async {
    final json = (await _readAll())[e3Id];
    return json == null ? null : Submission.fromJson(json as Map<String, dynamic>);
  }

  Future<void> write(Submission submission) async {
    final all = await _readAll();
    all[submission.e3Id] = submission.toJson();
    final file = await _file();
    await file.writeAsString(jsonEncode(all), flush: true);
  }
}
