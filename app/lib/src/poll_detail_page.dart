import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'aztec/aztec_config.dart';
import 'aztec/aztec_polls.dart';
import 'aztec/background_work.dart';
import 'aztec/aztec_store.dart';
import 'aztec/pending_action.dart';
import 'aztec/poll_models.dart';
import 'ui/errors.dart';
import 'ui/format.dart';
import 'ui/option_list.dart';
import 'ui/poll_widgets.dart';
import 'ui/steps.dart';
import 'ui/tally_card.dart';
import 'ui/theme.dart';
import 'ui/widgets.dart';

/// One poll: its rules and window, this phone's registration, the ballot, and the result.
class PollDetailPage extends StatefulWidget {
  const PollDetailPage({super.key, required this.polls, required this.poll});

  final AztecPolls polls;
  final Poll poll;

  @override
  State<PollDetailPage> createState() => _PollDetailPageState();
}

class _PollDetailPageState extends State<PollDetailPage> with WidgetsBindingObserver {
  late Poll _poll = widget.poll;
  AztecRoundStatus? _status;
  PollMemory _memory = PollMemory();
  SlotKey? _slot;
  Object? _error;
  Timer? _refresh;

  RegistrationSession? _registration;
  CastSession? _cast;
  CastSession? _mask;
  int? _selected;
  final _castKey = GlobalKey();
  final _maskKey = GlobalKey();

  AztecPollConfig get _config => widget.polls.config;
  int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  bool get _busy => (_registration?.active ?? false) || (_cast?.active ?? false) || (_mask?.active ?? false) || _discarding;

  /// A saved action is being removed (see [_discard]): no other action starts until it is done.
  bool _discarding = false;

  /// Why the saved action was kept when the voter asked to discard it.
  String? _discardNote;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
    _refresh = Timer.periodic(const Duration(seconds: 20), (_) => _load());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refresh?.cancel();
    _registration?.dispose();
    _cast?.dispose();
    _mask?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_load());
  }

  Future<void> _load() async {
    // A running registration or ballot owns the engine; the screen reloads when it ends.
    if ((_cast?.active ?? false) || (_mask?.active ?? false)) return;
    try {
      final polls = widget.polls;
      final poll = await polls.loadRound(_poll.e3Id, withScope: true);
      final status = await polls.roundStatus(poll);
      final memory = await polls.memory.read(poll.e3Id);
      // Ballots no receipt has settled (the app was closed after the node accepted them), votes and masks alike, are followed again.
      unawaited(polls.resumeConfirmations(poll.e3Id).then((followed) {
        if (followed > 0 && mounted) unawaited(_load());
      }).catchError((Object cause) => debugPrint('poll ${poll.e3Id}: could not follow its saved ballots: $cause')));
      final slot = await polls.secrets.slotKey(poll.e3Id);
      if (!mounted) return;
      setState(() {
        _poll = poll;
        _status = status;
        _memory = memory;
        _slot = slot;
        _error = null;
      });
      // An action the system stopped (the app was closed, the engine's process was taken back) continues from its last saved step. Inside the
      // error boundary, and before the automatic registration below: a failed read shows as a load error and is tried again on refresh.
      await _resumeSaved(poll);
      // The voter may have left while the saved action was read: nothing below touches a page that is gone.
      if (!mounted) return;
      // `--dart-define=AUTO_REGISTER=true` starts the registration once the poll is loaded (simulator tests).
      if (const bool.fromEnvironment('AUTO_REGISTER') && _registration == null && !_registered) _startRegistration();
    } catch (e) {
      debugPrint('poll ${_poll.e3Id}: load failed: $e');
      if (mounted) setState(() => _error = e);
    }
  }

  bool get _registered => _slot != null && (_status?.isRegistered(_slot!.address) ?? false);

  void _startRegistration() {
    _registration?.dispose();
    final session = widget.polls.registration(_poll)..addListener(_onSession);
    setState(() => _registration = session);
    unawaited(session.run());
  }

  Future<void> _cancelRegistration() async {
    await _registration?.cancel();
    if (mounted) setState(() => _registration = null);
  }

  void _startCast(int option) {
    _cast?.dispose();
    _runCast(widget.polls.cast(_poll, option));
  }

  /// Adds a mask (an empty ballot) to a registered slot: this phone's own, or a random one.
  void _startMask(MaskTarget target) {
    _mask?.dispose();
    _runMask(widget.polls.mask(_poll, target));
  }

  void _runCast(CastSession session) {
    session.addListener(_onSession);
    setState(() {
      _cast = session;
      _selected = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final panel = _castKey.currentContext;
      if (panel != null) Scrollable.ensureVisible(panel, duration: const Duration(milliseconds: 250), curve: Curves.easeOut, alignment: 0.05);
    });
    unawaited(session.run().then((_) {
      if (session.error == null) HapticFeedback.mediumImpact();
      return _load();
    }));
  }

  void _runMask(CastSession session) {
    session.addListener(_onSession);
    setState(() => _mask = session);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final panel = _maskKey.currentContext;
      if (panel != null) Scrollable.ensureVisible(panel, duration: const Duration(milliseconds: 250), curve: Curves.easeOut, alignment: 0.05);
    });
    unawaited(session.run().then((_) {
      if (session.error == null) HapticFeedback.mediumImpact();
      return _load();
    }));
  }

  var _resumeChecked = false;

  /// A session the voter or the recovery owns: set while the saved action is read, so that what the voter starts meanwhile is not replaced.
  bool get _hasSession => _busy || _registration != null || _cast != null || _mask != null;

  /// Continues the unfinished registration, vote or mask of the poll that the phone saved, once per visit (a failed check is tried again).
  Future<void> _resumeSaved(Poll poll) async {
    if (_resumeChecked || _hasSession) return;
    _resumeChecked = true;
    try {
      final saved = await widget.polls.pending.store.read('${poll.e3Id}');
      // Every await below can end with the voter having started an action: a session that exists now is not replaced.
      if (saved == null || !mounted || _hasSession) return;
      if (saved.kind == PendingKind.registration) {
        _startRegistration();
        return;
      }
      final session = await widget.polls.resumeCast(poll);
      if (session == null || !mounted || _hasSession) {
        session?.dispose();
        return;
      }
      if (session.isMask) {
        _runMask(session);
      } else {
        _runCast(session);
      }
    } catch (_) {
      _resumeChecked = false;
      rethrow;
    }
  }

  void _onSession() {
    if (!mounted) return;
    setState(() {});
    final registration = _registration;
    if (registration != null && registration.step == RegistrationStep.done) unawaited(_load());
    // A ballot the node did not include was taken back from the phone's memory.
    if (_cast?.confirmation == CastConfirmation.failed || _mask?.confirmation == CastConfirmation.failed) unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final phase = _poll.phase(_now, status);
    final (title, detail) = phaseText(_poll, phase, _now);
    // Back while an action runs would drop its screen and give up the foreground service the action needs: the app goes to the background
    // instead (Android), and the action keeps its panel and its service.
    return PopScope(
      canPop: !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(BackgroundService.instance.moveToBack());
      },
      child: Scaffold(
      body: PageFrame(
        onRefresh: _load,
        barLeading: TextButton.icon(
          onPressed: _busy ? null : () => Navigator.of(context).maybePop(),
          icon: const Icon(Icons.arrow_back, size: 18),
          label: const Text('All polls'),
        ),
        children: [
          if (_error != null) ...[
            Notice(error: _loadError(_error!), onRetry: _load),
            const SizedBox(height: 12),
          ],
          ..._header(phase, title, detail),
          const SizedBox(height: 16),
          _registrationPanel(phase),
          const SizedBox(height: 16),
          ..._votePanel(phase),
          if (phase == PollPhase.open) ..._maskPanel(),
          if (_poll.tally != null) ...[
            const SizedBox(height: 16),
            TallyCard(tally: _poll.tally!, mine: _memory.option, labels: [for (var i = 0; i < _poll.tally!.length; i++) _poll.optionLabel(i)]),
          ],
          const SizedBox(height: 16),
          _rulesPanel(),
          const SizedBox(height: 16),
          _aztecPanel(status, phase),
        ],
      ),
    ),
    );
  }

  UiError _loadError(Object error) {
    final described = describeError(error);
    return UiError('Could not load the poll', described.message, tone: described.tone, detail: described.detail);
  }

  /// The head of the page, as on the web: badge and number, the serif title, the phase in a line, then the description in its own card.
  List<Widget> _header(PollPhase phase, String title, String detail) {
    final meta = _poll.metadata;
    return [
      Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Wrap(spacing: 10, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          PollPill(phase),
          Text(pollEyebrow(_poll), style: AppText.eyebrow.copyWith(fontSize: 11)),
        ]),
      ),
      const SizedBox(height: 10),
      MediaQuery.withClampedTextScaling(maxScaleFactor: 1.3, child: Semantics(header: true, child: Text(_poll.title, style: AppText.title))),
      const SizedBox(height: 10),
      Text(title, style: AppText.section),
      const SizedBox(height: 2),
      Text(detail, style: AppText.bodyMuted),
      if (meta != null && meta.description.isNotEmpty) ...[
        const SizedBox(height: 16),
        Panel(child: Text(meta.description, style: AppText.body.copyWith(fontSize: 15, height: 1.5))),
      ],
    ];
  }

  /// Who can vote and when: the rule chips, a warning for test documents, and the window.
  Widget _rulesPanel() => Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const CardTitle('Who can vote'),
          RuleChips(_poll.rules),
          const SizedBox(height: 12),
          const Text('Voters register with ZKPassport on Aztec and cast their ballots from this phone.', style: AppText.bodyMuted),
          if (_poll.rules.allowMockDocuments) ...[
            const SizedBox(height: 12),
            const Notice(error: UiError('Test documents', 'This poll accepts ZKPassport mock IDs, which anyone can create. Use it for testing only.', tone: ErrorTone.warning)),
          ],
          const SizedBox(height: 12),
          const Rule(),
          const SizedBox(height: 6),
          RulesRows(_poll.rules),
          FactRow('Voting opens', formatLocal(_poll.opensAt)),
          FactRow('Voting closes', formatLocal(_poll.closesAt)),
          FactRow('Options', '${_poll.numOptions}', mono: true),
        ]),
      );

  Widget _aztecPanel(AztecRoundStatus? status, PollPhase phase) {
    final tx = status?.txs.keyPublished;
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const CardTitle('On Aztec'),
        if (status == null)
          const Padding(padding: EdgeInsets.symmetric(vertical: 4), child: Skeleton(width: 160))
        else ...[
          FactRow('Round', status.closed ? 'Closed' : (status.opened ? 'Open' : 'Not relayed yet'), valueColor: status.opened ? AppColors.green : AppColors.warning),
          FactRow('Committee key', status.keyPublished ? 'Relayed' : 'Waiting', valueColor: status.keyPublished ? AppColors.green : AppColors.warning),
          FactRow('Registered voters', '${status.members.length}', mono: true),
          FactRow('Ballots cast', '${status.inputs}', mono: true),
          if (phase == PollPhase.noBallots) const FactRow('Tally', 'Nothing to tally (0 ballots)'),
          if (tx != null) ...[
            const SizedBox(height: 4),
            AppButton(label: 'Key transaction on Aztec', icon: Icons.open_in_new, kind: ButtonKind.outline, onPressed: () => openLink(context, _config.aztecTxUrl(tx))),
          ],
        ],
      ]),
    );
  }

  // -------------------------------------------------------------------------------------------------------------
  // Registration
  // -------------------------------------------------------------------------------------------------------------

  Widget _registrationPanel(PollPhase phase) {
    final session = _registration;
    final registered = _registered;
    final open = phase == PollPhase.open || phase == PollPhase.scheduled || phase == PollPhase.preparing;
    final canRegister = (_status?.opened ?? false) && open && !_busy;
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        CardTitle('Your registration', trailing: registered ? const Icon(Icons.check_circle, size: 22, color: AppColors.green) : null),
        if (session != null && (session.active || session.step == RegistrationStep.failed)) ..._registrationProgress(session)
        else if (registered) ..._registeredBody()
        else ...[
          Text(
            'Scan your passport or ID card once in the ZKPassport app. The proof establishes that you meet the rules and that this '
            'document has not registered for this poll before. Your phone then registers a key for this poll on Aztec.',
            style: AppText.bodyMuted,
          ),
          const TextLink('Learn how your information is handled', url: SiteLinks.faq),
          const SizedBox(height: 12),
          AppButton(
            label: 'Register with ZKPassport',
            icon: Icons.badge_outlined,
            onPressed: canRegister ? _startRegistration : null,
          ),
          if (!canRegister && !_busy) ...[
            const SizedBox(height: 8),
            Meta((_status?.opened ?? false) ? 'Registration is closed.' : 'The round is not open on Aztec yet.'),
          ],
        ],
      ]),
    );
  }

  List<Widget> _registeredBody() {
    final tx = _memory.registrationTx ?? _status?.txs.members.elementAtOrNull(_status!.members.indexWhere((m) => m.toLowerCase() == _slot!.address.toLowerCase()));
    return [
      const Text('Registered. Your phone holds the key of its slot for this poll, so it can vote.', style: AppText.bodyMuted),
      const SizedBox(height: 8),
      FactRow('Slot', shortAddress(_slot!.address), mono: true),
      if (tx != null) ...[
        const SizedBox(height: 4),
        AppButton(label: 'Registration on Aztec', icon: Icons.open_in_new, kind: ButtonKind.outline, onPressed: () => openLink(context, _config.aztecTxUrl(tx))),
      ],
    ];
  }

  List<Widget> _registrationProgress(RegistrationSession s) {
    final failed = s.step == RegistrationStep.failed;
    RowState rowState(RegistrationStep step) {
      if (failed) return RowState.pending;
      if (s.step.index > step.index) return RowState.done;
      return s.step == step ? RowState.active : RowState.pending;
    }

    final steps = <(RegistrationStep, String)>[
      (RegistrationStep.preparing, 'Prepare the account and the prover'),
      (RegistrationStep.waitingForPassport, 'Open the ZKPassport app'),
      (RegistrationStep.scanned, 'Review and accept the request'),
      (RegistrationStep.provingOnPhone, 'Proof made by ZKPassport'),
      (RegistrationStep.registering, 'Register on Aztec'),
    ];
    return [
      if (!failed) (s.detailSince == null ? Text(s.detail, style: AppText.bodyMuted) : ElapsedText(s.detail, since: s.detailSince!, style: AppText.bodyMuted)),
      if (failed) Notice(error: _registrationError(s.error ?? 'Registration stopped.', s.errorDetail, s.errorReport)),
      const SizedBox(height: 8),
      if (!failed)
        for (final (i, (step, label)) in steps.indexed)
          StepRow(
            number: i + 1,
            label: label,
            state: rowState(step),
            detail: s.step == step && step == RegistrationStep.waitingForPassport ? (s.bridgeConnected ? 'Connected to the ZKPassport bridge' : 'Connecting to the ZKPassport bridge') : null,
          ),
      if (s.step == RegistrationStep.registering) const Padding(padding: EdgeInsets.only(top: 4), child: Meta('Keep the app open. Your phone proves the Aztec transaction itself.')),
      const SizedBox(height: 12),
      if (!failed && s.url != null && s.step.index < RegistrationStep.registering.index) ...[
        AppButton(label: 'Open ZKPassport', icon: Icons.open_in_new, onPressed: () => s.openPassportApp()),
        const SizedBox(height: 8),
      ],
      if (!failed && s.url != null && s.step.index < RegistrationStep.registering.index)
        AppButton(label: 'Copy request link', icon: Icons.content_copy_outlined, kind: ButtonKind.ghost, compact: true, onPressed: () => copyText(context, s.url!, 'Copied the request link')),
      if (failed || s.step == RegistrationStep.registering)
        AppButton(label: 'Copy timings', icon: Icons.timer_outlined, kind: ButtonKind.ghost, compact: true, onPressed: () => copyText(context, '${s.stopwatch.elapsed.inSeconds} s\n${s.perfText}', 'Copied the timings')),
      if (failed) AppButton(label: s.hasSavedProgress ? 'Try again from the saved progress' : 'Try again', icon: Icons.refresh, onPressed: _startRegistration),
      if (failed && s.hasSavedProgress) ...[
        const SizedBox(height: 8),
        AppButton(label: 'Scan again', kind: ButtonKind.ghost, compact: true, onPressed: _busy ? null : () => _scanAgain()),
        if (_discardNote != null) ...[const SizedBox(height: 8), Meta(_discardNote!)],
      ],
      if (failed || s.step.index < RegistrationStep.registering.index) ...[
        const SizedBox(height: 8),
        AppButton(label: failed ? 'Close' : 'Cancel', kind: ButtonKind.outline, onPressed: _cancelRegistration),
      ],
    ];
  }

  UiError _registrationError(String message, String? detail, String? report) {
    final described = describeError(message.contains('PollBlocked') ? PollBlocked(message) : Exception(message));
    return UiError('Registration stopped', message, tone: described.tone, detail: detail, report: report);
  }

  // -------------------------------------------------------------------------------------------------------------
  // The ballot
  // -------------------------------------------------------------------------------------------------------------

  List<Widget> _votePanel(PollPhase phase) {
    final session = _cast;
    final voted = _memory.voteTx != null;
    final canVote = phase == PollPhase.open && _registered && !_busy;
    final labels = [for (var i = 0; i < _poll.numOptions; i++) _poll.optionLabel(i)];
    return [
      if (session != null) ...[
        SizedBox(key: _castKey, height: 0),
        _castPanel(session),
        const SizedBox(height: 16),
      ] else if (voted) ...[
        _votedPanel(),
        const SizedBox(height: 16),
      ],
      if (phase == PollPhase.open && (session == null || !session.active))
        Panel(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            CardTitle(voted ? 'Change your vote' : 'Cast your vote'),
            Text(
              !_registered
                  ? 'Register with your passport first. Then you can vote here.'
                  : (voted ? 'Your last ballot counts. Pick an option to replace it.' : 'Pick one option. You can change it while voting is open.'),
              style: AppText.bodyMuted,
            ),
            const SizedBox(height: 12),
            OptionList(count: _poll.numOptions, labels: labels, selected: _selected, enabled: canVote, onSelected: (i) => setState(() => _selected = i)),
            const SizedBox(height: 16),
            AppButton(
              label: 'Cast private vote',
              icon: Icons.lock_outline,
              kind: ButtonKind.green,
              onPressed: canVote && _selected != null ? () => _startCast(_selected!) : null,
            ),
            const SizedBox(height: 10),
            Text(
              canVote
                  ? (_selected == null ? 'Choose an option to continue.' : 'Your phone encrypts and proves your vote, then sends it to Aztec. Your choice stays secret.')
                  : (_registered ? 'Voting is not available right now.' : 'Only registered voters can vote.'),
              style: AppText.meta,
              textAlign: TextAlign.center,
            ),
          ]),
        ),
    ];
  }

  // -------------------------------------------------------------------------------------------------------------
  // Masks
  // -------------------------------------------------------------------------------------------------------------

  List<Widget> _maskPanel() {
    final session = _mask;
    final last = _memory.lastMask;
    final canMask = _registered && !_busy;
    return [
      if (session != null) ...[
        const SizedBox(height: 16),
        SizedBox(key: _maskKey, height: 0),
        _castPanel(session),
      ],
      if (session == null || !session.active) ...[
        const SizedBox(height: 16),
        Panel(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const CardTitle('Optional: add a mask'),
            const Text(
              "A mask is an empty encrypted ballot added to a verified voter's slot. Only verified voters can add one, and each voter's "
              "ballots and masks together are capped per poll. It never changes anyone's choice, but on Aztec it looks exactly like a vote "
              'or a re-vote, so nobody can reliably prove from the chain how a voter ultimately voted. Masking a random voter gives them cover; '
              'masking your own ballot covers your own activity.',
              style: AppText.bodyMuted,
            ),
            if (last != null) ...[
              const SizedBox(height: 12),
              const Rule(),
              const SizedBox(height: 6),
              FactRow('Last mask', formatLocal(last.at)),
              FactRow('Transaction', shortAddress(last.tx), mono: true),
              const SizedBox(height: 8),
              AppButton(label: 'View on Aztec', icon: Icons.open_in_new, kind: ButtonKind.outline, onPressed: () => openLink(context, _config.aztecTxUrl(last.tx))),
            ],
            const SizedBox(height: 16),
            AppButton(label: 'Mask a random voter', icon: Icons.shuffle, kind: ButtonKind.outline, onPressed: canMask ? () => _startMask(MaskTarget.random) : null),
            const SizedBox(height: 8),
            AppButton(label: 'Mask my own ballot', icon: Icons.person_outline, kind: ButtonKind.outline, onPressed: canMask ? () => _startMask(MaskTarget.self) : null),
            if (!canMask) ...[
              const SizedBox(height: 10),
              Text(_registered ? 'Another action is running.' : 'Only registered voters can add a mask.', style: AppText.meta, textAlign: TextAlign.center),
            ],
          ]),
        ),
      ],
    ];
  }

  Widget _votedPanel() {
    final tx = _memory.voteTx!;
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.check_circle, size: 24, color: AppColors.green),
          const SizedBox(width: 12),
          Expanded(child: Semantics(header: true, child: const Text('Vote cast', style: AppText.card))),
        ]),
        const SizedBox(height: 8),
        const Text(
          'Your encrypted ballot is on Aztec (confirmed once proven). Your vote is secret. Not even an individual member of the committee can decrypt it. Only the final tally is decrypted.',
          style: AppText.bodyMuted,
        ),
        const SizedBox(height: 12),
        const Rule(),
        const SizedBox(height: 6),
        FactRow('Your choice', _memory.option == null ? 'Unknown' : _poll.optionLabel(_memory.option!)),
        FactRow('Transaction', shortAddress(tx), mono: true),
        const SizedBox(height: 8),
        AppButton(label: 'View on Aztec', icon: Icons.open_in_new, kind: ButtonKind.outline, onPressed: () => openLink(context, _config.aztecTxUrl(tx))),
      ]),
    );
  }

  Widget _castPanel(CastSession s) {
    final failed = s.error != null;
    final done = s.step == CastStep.done;
    final mask = s.isMask;
    final noun = mask ? 'Mask' : 'Vote';
    final title = failed
        ? '$noun stopped'
        : done
            ? (s.confirmation == CastConfirmation.included ? '$noun cast' : '$noun sent')
            : (s.resuming ? 'Resuming your ${noun.toLowerCase()}…' : (mask ? 'Adding a mask on your phone' : 'Voting on your phone'));
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(failed ? Icons.error_outline : (done ? Icons.check_circle : Icons.lock_outline), size: 24, color: failed ? AppColors.negative : (done ? AppColors.green : AppColors.ink)),
          const SizedBox(width: 12),
          Expanded(child: Semantics(header: true, liveRegion: true, child: Text(title, style: AppText.card))),
          if (s.stopwatch.isRunning) _Clock(s.stopwatch),
        ]),
        const SizedBox(height: 8),
        if (failed) ...[
          Notice(error: _castError(s), onRetry: () => mask ? _startMask(s.maskTarget!) : _startCast(s.option!)),
          if (s.hasSavedProgress) ...[
            const SizedBox(height: 8),
            const Meta('Your progress is saved on this phone. Retry carries on from the last saved step.'),
            const SizedBox(height: 8),
            AppButton(label: 'Discard saved progress and start over', kind: ButtonKind.ghost, compact: true, onPressed: _busy ? null : () => _startOver(s)),
            if (_discardNote != null) ...[const SizedBox(height: 8), Meta(_discardNote!)],
          ],
        ] else ...[
          Text(
            done
                ? (s.confirmation == CastConfirmation.included
                    ? 'Your encrypted ${mask ? 'mask' : 'ballot'} is in an Aztec block${s.blockNumber == null ? '' : ' (block ${s.blockNumber})'}. ${s.headNote} ${mask ? 'It does not change anyone\'s choice.' : 'Your vote is secret.'}'
                    : 'The Aztec node accepted your encrypted ${mask ? 'mask' : 'ballot'}. Waiting for the block that includes it. ${mask ? 'It does not change anyone\'s choice.' : 'Your vote is secret.'}')
                : (s.resuming
                    ? 'Carrying on from the progress saved on this phone${s.restored.isEmpty ? '' : ': ${s.restored.map((r) => castStepLabel(r, mask: mask).toLowerCase()).join(', ')} are not repeated'}.'
                    : 'Your phone makes the proofs and the Aztec transaction itself. It takes a few minutes. You can leave the app: it keeps working in the background.'),
            style: AppText.bodyMuted,
          ),
        ],
        const SizedBox(height: 16),
        for (final step in CastStep.values) _castRow(s, step, failed),
        if (done && s.txHash != null) ...[
          const SizedBox(height: 8),
          FactRow('Transaction', shortAddress(s.txHash!), mono: true),
          const SizedBox(height: 8),
          AppButton(label: 'View on Aztec', icon: Icons.open_in_new, kind: ButtonKind.outline, onPressed: () => openLink(context, _config.aztecTxUrl(s.txHash!))),
        ],
        if (done || failed) ...[
          const SizedBox(height: 8),
          AppButton(label: 'Copy timings', icon: Icons.timer_outlined, kind: ButtonKind.ghost, compact: true, onPressed: () => copyText(context, '${s.stepsText}\n${s.perfText}', 'Copied the timings')),
        ],
      ]),
    );
  }

  Widget _castRow(CastSession s, CastStep step, bool failed) {
    final index = CastStep.values.indexOf(step);
    final current = CastStep.values.indexOf(s.step);
    final done = s.step == CastStep.done;
    final state = done || index < current ? RowState.done : (index == current ? RowState.active : RowState.pending);
    final begin = s.startedAt[step];
    final next = index + 1 < CastStep.values.length ? s.startedAt[CastStep.values[index + 1]] : null;
    return StepRow(
      number: index + 1,
      label: castStepLabel(step, mask: s.isMask),
      state: state,
      detail: state == RowState.active && !failed && !done ? s.detail : (state == RowState.done && s.restored.contains(step) ? 'Restored from saved progress' : null),
      since: state == RowState.active ? s.detailSince : null,
      took: state == RowState.done && begin != null && next != null ? next - begin : null,
      failed: failed && state == RowState.active,
    );
  }

  /// Throws away the ZKPassport proof (or the proven registration) the phone saved and registers from a new scan. A registration
  /// transaction that may be with the node is kept (see [AztecPolls.discardPending]).
  Future<void> _scanAgain() async {
    if (await _discard(_registration?.actionId) && mounted) _startRegistration();
  }

  /// Throws away what an unfinished ballot saved (the proofs, the option, the proven transaction) and votes or masks again from the start. The
  /// staging pass it spent stays spent. Only this ballot's own saved action goes, and nothing is started until that is settled.
  Future<void> _startOver(CastSession s) async {
    if (!await _discard(s.actionId) || !mounted) return;
    if (s.isMask) {
      _startMask(s.maskTarget!);
    } else {
      _startCast(s.option!);
    }
  }

  /// Removes the saved action [actionId] and returns whether it is gone. While it runs no other action can be started (the buttons are off), so
  /// nothing starts under the removal. A transaction that may be with the node is not removed: the voter is told why, and what is saved stays.
  Future<bool> _discard(String? actionId) async {
    setState(() {
      _discarding = true;
      _discardNote = null;
    });
    try {
      await widget.polls.discardPending(_poll.e3Id, actionId: actionId);
      return true;
    } on PollBlocked catch (blocked) {
      if (mounted) setState(() => _discardNote = blocked.message);
      return false;
    } catch (cause) {
      debugPrint('poll ${_poll.e3Id}: could not discard the saved progress: $cause');
      if (mounted) setState(() => _discardNote = 'The saved progress could not be removed: $cause');
      return false;
    } finally {
      if (mounted) setState(() => _discarding = false);
    }
  }

  UiError _castError(CastSession s) =>
      UiError(s.isMask ? 'The mask stopped' : 'The vote stopped', s.error!, tone: ErrorTone.negative, detail: s.errorDetail, report: s.errorReport);
}

/// A stopwatch that ticks once a second.
class _Clock extends StatefulWidget {
  const _Clock(this.clock);

  final Stopwatch clock;

  @override
  State<_Clock> createState() => _ClockState();
}

class _ClockState extends State<_Clock> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => mounted ? setState(() {}) : null);
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(formatClock(widget.clock.elapsed), style: AppText.mono.copyWith(color: AppColors.muted));
}
