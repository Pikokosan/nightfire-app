import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import 'controller/radio_session.dart';
import 'controller/show_checklist.dart';
import 'demo/demo_mode.dart';
import 'log/show_log.dart';
import 'transport/native_usb_transport.dart';
import 'transport/radio_transport.dart';
import 'widgets/field_modules_panel.dart';
import 'widgets/command_interface_panel.dart';
import 'transport/emulator_relay_transport.dart';
import 'widgets/checklist_panel.dart';
import 'widgets/controller_navigation.dart';
import 'widgets/demo_arm_key.dart';
import 'widgets/scripts_panel.dart';
import 'scripts/script_document.dart';
import 'controller/field_module.dart';
import 'widgets/maintenance_tools.dart';
import 'widgets/mesh_panel.dart';
import 'controller/system_arm_status.dart';
import 'widgets/arm_key_dialog.dart';
import 'widgets/manual_fire_panel.dart';
import 'widgets/firmware_panel.dart';
import 'widgets/settings_panel.dart';
import 'widgets/show_log_panel.dart';
import 'scripts/saved_shows.dart';
import 'settings/battery_settings.dart';

/// Indexes of these tabs in [ControllerNavigation.destinations].
const kScriptsSection = 2;
const kChecklistSection = 3;
const kRadioSection = 4;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final batterySettings = await BatterySettings.load();
  final demoMode = await DemoMode.load();
  final showLog = await ShowLog.open();
  final savedShows = await SavedShows.open();
  runApp(
    NightfireApp(
      batterySettings: batterySettings,
      demoMode: demoMode,
      showLog: showLog,
      savedShows: savedShows,
    ),
  );
}

class NightfireApp extends StatelessWidget {
  const NightfireApp({
    super.key,
    this.batterySettings,
    this.demoMode = false,
    this.showLog,
    this.savedShows,
  });
  final BatterySettings? batterySettings;
  final bool demoMode;
  final ShowLog? showLog;
  final SavedShows? savedShows;
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Nightfire',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      brightness: Brightness.dark,
      colorSchemeSeed: const Color(0xffff8a35),
      scaffoldBackgroundColor: const Color(0xff10151d),
      useMaterial3: true,
    ),
    home: RadioPage(
      demoMode: demoMode,
      showLog: showLog,
      savedShows: savedShows,
    ),
    builder: (context, child) => BatterySettingsScope(
      settings: batterySettings ?? BatterySettings(),
      child: child!,
    ),
  );
}

class RadioPage extends StatefulWidget {
  const RadioPage({
    super.key,
    this.transport,
    this.pickScript,
    this.releaseRadioWhenPaused,
    this.keepScreenOn,
    this.radioAttached,
    this.demoMode = false,
    this.showLog,
    this.savedShows,
  });
  final RadioTransport? transport;
  final Future<ScriptSource?> Function()? pickScript;

  /// Disconnect when the app is paused. Defaults to Android, which may stop a
  /// backgrounded app; a minimised desktop window keeps the show connected.
  final bool? releaseRadioWhenPaused;

  /// Holds the screen on (true) or lets it time out. Defaults to the Android
  /// window flag; other platforms do nothing.
  final Future<void> Function(bool on)? keepScreenOn;

  /// Fires when the radio is plugged in. Defaults to Android's USB events;
  /// without it the radio is never connected automatically.
  final Stream<void>? radioAttached;

  /// Start on the simulated modules; Settings changes it while running.
  final bool demoMode;

  /// Without one, the log lasts until the app closes.
  final ShowLog? showLog;

  /// Without this, loaded scripts are not kept.
  final SavedShows? savedShows;
  @override
  State<RadioPage> createState() => _RadioPageState();
}

class _RadioPageState extends State<RadioPage> with WidgetsBindingObserver {
  RadioSession? _session;
  List<RadioDevice> _devices = [];
  String? _selected;
  String? _scanError;
  bool _scanning = false;
  bool _useRelay = false;
  int _section = 0;
  ScriptDocument? _loadedScript;
  ModuleFocus? _moduleFocus;
  bool _scriptPickerOpen = false;
  bool _waitingForPickerResume = false;
  (RadioSession, String)? _pickerConnection;

  void _finishPickerCycle() {
    _waitingForPickerResume = false;
    final previous = _pickerConnection;
    _pickerConnection = null;
    // Android can abort the emulator relay's TCP socket while the external
    // picker is foregrounded. Recover only the connection this picker owned.
    if (previous != null &&
        identical(previous.$1, _session) &&
        !previous.$1.ready &&
        !previous.$1.busy) {
      unawaited(previous.$1.connect(previous.$2));
    }
  }

  void _pickingScriptChanged(bool open) {
    _scriptPickerOpen = open;
    if (open) {
      _waitingForPickerResume = true;
      final session = _session;
      _pickerConnection = session?.ready == true && _selected != null
          ? (session!, _selected!)
          : null;
    } else if (WidgetsBinding.instance.lifecycleState ==
        AppLifecycleState.resumed) {
      _finishPickerCycle();
    }
    // Android may deliver the picker result before the activity resumes.
    // Retain the exemption until both the result and resumed state arrive.
  }

  Widget _page(String name, List<Widget> children) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 1120),
      child: ListView(
        primary: false,
        key: PageStorageKey(name),
        padding: EdgeInsets.all(
          MediaQuery.sizeOf(context).width < 600 ? 16 : 24,
        ),
        children: children,
      ),
    ),
  );

  late final ShowLog _log = widget.showLog ?? ShowLog();

  /// The Checks page shows the log instead of the checklist.
  bool _showingLog = false;

  /// Shows [session] on every page and records it in the log.
  void _adopt(RadioSession? session) {
    _session = session
      ?..log = _log
      ..beforeArming = (() => _logChecklist(session))
      ..addListener(_update);
  }

  /// Records how the checklist stood when arming began, so the log shows
  /// what was known and gone ahead with.
  void _logChecklist(RadioSession session) {
    final script = _loadedScript;
    if (!mounted || script == null) return;
    final checklist = ShowChecklist.check(
      session,
      script,
      BatterySettingsScope.of(context),
      arming: true,
    );
    final stops = checklist.verdict == ShowVerdict.noGo;
    _log.add(
      stops ? ShowLogKind.warning : ShowLogKind.info,
      'Checklist before arming: ${checklist.label}',
    );
    for (final item in checklist.items) {
      if (item.state == CheckState.pass) continue;
      _log.add(
        item.stopsShow ? ShowLogKind.warning : ShowLogKind.info,
        '${item.title}: '
        '${item.problems.isEmpty ? item.summary : item.problems.map((p) => p.text).join('; ')}',
      );
    }
  }

  /// Closes the current session, which disconnects its radio, and continues
  /// on [next]. Pages are rebuilt, so nothing read or loaded with one radio
  /// carries over to another.
  void _useSession(RadioSession? next) {
    _session?.removeListener(_update);
    _session?.dispose();
    _adopt(next);
    setState(() {
      _useRelay = false;
      _devices = [];
      _selected = null;
      _loadedScript = null;
      _moduleFocus = null;
      _pickerConnection = null;
      _scanError = null;
    });
    _syncKeepScreenOn();
  }

  void _selectTransport(bool relay) {
    _useSession(
      RadioSession(relay ? EmulatorRelayTransport() : NativeUsbTransport()),
    );
    _useRelay = relay;
    unawaited(_scan());
  }

  /// The real radio's session, or null where USB isn't supported.
  RadioSession? _realSession() =>
      widget.transport != null || Platform.isAndroid || Platform.isWindows
      ? RadioSession(widget.transport ?? NativeUsbTransport())
      : null;

  DemoSession? get _demo => switch (_session) {
    final DemoSession demo => demo,
    _ => null,
  };

  /// Demo mode drops the real radio, so it waits until nothing on it can be
  /// armed. A demo can be left at any time.
  bool get _canChangeDemo {
    final session = _session;
    if (session == null || session.isDemo) return true;
    final master = session.master;
    return !session.busy &&
        !_autoConnecting &&
        !master.stopping &&
        !master.running &&
        !master.paused &&
        !master.stepping &&
        master.armed.isEmpty &&
        !(session.ready && master.interrupted);
  }

  void _setDemo(bool on) {
    if (on == (_demo != null) || !_canChangeDemo) return;
    unawaited(DemoMode.save(on));
    if (on) {
      _startDemo();
      return;
    }
    _useSession(_realSession());
    _findRadio();
  }

  void _startDemo() {
    _autoConnectWanted = false;
    final demo = DemoSession();
    _useSession(demo);
    unawaited(demo.start());
  }

  /// Connects the plugged-in radio where that is automatic, else lists it.
  void _findRadio() {
    if (_session == null) return;
    if (_attachedReader == null) {
      unawaited(_scan());
    } else {
      _autoConnectWanted = true;
      unawaited(_autoConnect());
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final attached =
        widget.radioAttached ??
        (widget.transport == null && Platform.isAndroid
            ? NativeUsbTransport.radioAttached
            : null);
    _attachedReader = attached?.listen((_) {
      // Android also opens the app for a plugged-in radio, which grants
      // USB access. Let that land first so it need not ask again.
      _attachedTimer?.cancel();
      _attachedTimer = Timer(const Duration(milliseconds: 800), () {
        if (_demo != null) return; // The demo leaves the real radio alone.
        _autoConnectWanted = true;
        unawaited(_autoConnect());
      });
    });
    if (widget.demoMode) {
      final demo = DemoSession();
      _adopt(demo);
      unawaited(demo.start());
    } else {
      _adopt(_realSession());
      _findRadio();
    }
  }

  StreamSubscription<void>? _attachedReader;
  Timer? _attachedTimer;

  /// Set once per plug-in (and at app start), so a Disconnect by the operator
  /// or a failed connection is left alone until the radio is plugged in again.
  bool _autoConnectWanted = false;
  bool _autoConnecting = false;

  Future<void> _autoConnect() async {
    final session = _session;
    if (!_autoConnectWanted ||
        _autoConnecting ||
        session == null ||
        session.isDemo) {
      return;
    }
    // Retried from _update and on resume: a connection made in the background
    // would be dropped again by the pause.
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (session.busy ||
        session.master.stopping ||
        _scanning ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed)) {
      return;
    }
    _autoConnectWanted = false;
    if (session.ready || _useRelay) return;
    _autoConnecting = true;
    try {
      await session.preferencesLoaded;
      await _scan();
      if (!mounted ||
          !identical(session, _session) ||
          !session.autoConnect ||
          session.ready ||
          session.busy) {
        return;
      }
      final radios = _devices.where((device) => device.isRadio).toList();
      if (radios.length != 1) return; // With two, the operator chooses.
      setState(() => _selected = radios.single.id);
      await session.connect(radios.single.id);
    } finally {
      _autoConnecting = false;
    }
  }

  Color _armColor(SystemArmLevel level) => switch (level) {
    SystemArmLevel.safe => Colors.lightGreen,
    SystemArmLevel.commandArmed => Colors.orange,
    SystemArmLevel.systemArmed => Colors.redAccent,
    SystemArmLevel.error => Theme.of(context).colorScheme.error,
    SystemArmLevel.unknown => Colors.amber,
  };

  void _update() {
    if (!mounted) return;
    setState(() {});
    _syncArmKeyDialog();
    _syncKeepScreenOn();
    if (_autoConnectWanted) unawaited(_autoConnect());
  }

  bool _screenHeldOn = false;

  /// A screen timeout pauses the app and so drops the radio. Hold the screen
  /// on while the radio is connected or USB is in use (such as a USB install).
  void _syncKeepScreenOn({bool release = false}) {
    final session = _session;
    final hold =
        !release &&
        session != null &&
        !session.isDemo &&
        (session.ready || session.busy);
    if (hold == _screenHeldOn) return;
    final apply =
        widget.keepScreenOn ??
        (Platform.isAndroid ? NativeUsbTransport.keepScreenOn : null);
    _screenHeldOn = hold;
    if (apply == null) return;
    unawaited(
      apply(hold).catchError((Object error) {
        debugPrint('Keep screen on ($hold) failed: $error');
      }),
    );
  }

  bool _armKeyDialogOpen = false;
  // Set when the operator hides the dialog; cleared once the lockout ends,
  // so the next lockout shows it again.
  bool _armKeyDialogHidden = false;

  void _syncArmKeyDialog() {
    final session = _session;
    final lockout = session != null && session.ready && session.armKeyLockout;
    if (!lockout) _armKeyDialogHidden = false;
    if (!lockout || _armKeyDialogOpen || _armKeyDialogHidden) return;
    _armKeyDialogOpen = true;
    showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ArmKeyDialog(session: session),
    ).then((hidden) {
      _armKeyDialogOpen = false;
      if (hidden == true) _armKeyDialogHidden = true;
    });
  }

  Future<void> _scan() async {
    if (_scanning || _session == null) return;
    setState(() {
      _scanning = true;
      _scanError = null;
    });
    try {
      final session = _session!;
      final devices = await session.transport.devices();
      if (!mounted || !identical(session, _session)) return;
      setState(() {
        _devices = devices;
        _selected = devices.isEmpty ? null : devices.first.id;
      });
    } catch (error) {
      if (mounted) setState(() => _scanError = '$error');
    } finally {
      if (mounted) setState(() => _scanning = false);
      if (mounted && _autoConnectWanted) unawaited(_autoConnect());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_scriptPickerOpen) {
      if (_waitingForPickerResume) _finishPickerCycle();
    }
    if (state == AppLifecycleState.resumed) unawaited(_autoConnect());
    if (state == AppLifecycleState.detached) _pickerConnection = null;
    if (_demo case final demo?) {
      // Nothing real is held, so a demo stays as it is in the background.
      if (state == AppLifecycleState.resumed && !demo.ready && !demo.busy) {
        unawaited(demo.start());
      }
      return;
    }
    if (state == AppLifecycleState.detached ||
        ((widget.releaseRadioWhenPaused ?? Platform.isAndroid) &&
            state == AppLifecycleState.paused &&
            !_waitingForPickerResume)) {
      unawaited(_session?.disconnect());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _syncKeepScreenOn(release: true);
    _attachedTimer?.cancel();
    unawaited(_attachedReader?.cancel());
    _session?.removeListener(_update);
    _session?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final demo = _demo;
    final busy = session?.busy ?? false;
    final connectionPage = Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 850),
        child: ListView(
          primary: false,
          key: const PageStorageKey('radio'),
          padding: EdgeInsets.all(
            MediaQuery.sizeOf(context).width < 600 ? 16 : 24,
          ),
          children: [
            Text(
              'Radio connection',
              style: Theme.of(context).textTheme.headlineLarge,
            ),
            const SizedBox(height: 8),
            Text(
              demo == null
                  ? 'USB connection • Nightfire master controller'
                  : 'Demo mode • simulated radio and modules',
            ),
            const SizedBox(height: 16),
            if (session == null)
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(20),
                  child: Text(
                    'The shared application is ready for this platform. Its USB adapter is not implemented yet. Android and Windows USB are supported.',
                  ),
                ),
              )
            else if (demo != null) ...[
              const Text(
                'The real radio is not connected, and plugging one in does '
                'nothing, until demo mode is turned off.',
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  FilledButton.icon(
                    onPressed: busy ? null : _startDemo,
                    icon: const Icon(Icons.restart_alt),
                    label: const Text('Restart demo'),
                  ),
                  OutlinedButton(
                    onPressed: () => _setDemo(false),
                    child: const Text('Turn off demo mode'),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              if (busy) const LinearProgressIndicator(),
              const SizedBox(height: 12),
              Text(session.status),
              RadioMaintenance(session: session),
            ] else ...[
              if (kDebugMode && Platform.isAndroid)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Local emulator relay'),
                  subtitle: const Text(
                    'Development only • PC USB serial connection; physical devices use direct USB',
                  ),
                  value: _useRelay,
                  onChanged: busy || session.ready ? null : _selectTransport,
                ),
              if (_useRelay)
                const Text(
                  'DEVELOPMENT RELAY — this is not Android USB passthrough.',
                  style: TextStyle(color: Colors.amber),
                ),
              if (_devices.isNotEmpty)
                DropdownButtonFormField<String>(
                  key: ValueKey('$_useRelay-$_selected'),
                  initialValue: _selected,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'USB radio'),
                  items: _devices
                      .map(
                        (device) => DropdownMenuItem(
                          value: device.id,
                          child: Text(
                            device.label,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      )
                      .toList(),
                  onChanged: busy || session.ready
                      ? null
                      : (value) => setState(() => _selected = value),
                ),
              if (_devices.isEmpty)
                const Text(
                  'No Nightfire USB radio found. Attach the nice!nano with a USB data cable, then scan.',
                ),
              if (_scanError != null)
                Text(_scanError!, style: const TextStyle(color: Colors.amber)),
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  OutlinedButton.icon(
                    onPressed: busy || _scanning || session.ready
                        ? null
                        : _scan,
                    icon: const Icon(Icons.usb),
                    label: Text(_useRelay ? 'Select relay' : 'Scan USB'),
                  ),
                  FilledButton.icon(
                    onPressed: busy || _selected == null || session.ready
                        ? null
                        : () => session.connect(_selected!),
                    icon: const Icon(Icons.link),
                    label: const Text('Connect'),
                  ),
                  OutlinedButton(
                    onPressed: busy || !session.ready ? null : session.refresh,
                    child: const Text('Refresh status'),
                  ),
                  TextButton(
                    onPressed: busy || !session.ready
                        ? null
                        : session.disconnect,
                    child: const Text('Disconnect'),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              if (busy) const LinearProgressIndicator(),
              const SizedBox(height: 12),
              Text(session.status),
              if (session.lastUpdate != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Snapshot: ${session.lastUpdate!.toLocal().toString().split('.').first} • refresh for current data',
                  ),
                ),
              const SizedBox(height: 16),
              ExpansionTile(
                key: const PageStorageKey('radio-details'),
                title: const Text('Radio details'),
                children: [
                  for (final entry in session.values.entries)
                    Card(
                      child: ListTile(
                        title: Text(entry.key),
                        trailing: Text(entry.value),
                      ),
                    ),
                ],
              ),
              RadioMaintenance(session: session),
            ],
          ],
        ),
      ),
    );

    final armStatus = session == null
        ? const SystemArmStatus(SystemArmLevel.unknown, 'ARM STATE UNKNOWN')
        : SystemArmStatus.from(session);
    return Scaffold(
      appBar: AppBar(
        title: const Text('NIGHTFIRE'),
        actions: [if (demo != null) DemoArmKey(session: demo)],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              color: Theme.of(context).colorScheme.surfaceContainer,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 24,
                    runSpacing: 8,
                    children: [
                      Text(
                        demo != null
                            ? '● DEMO MODE'
                            : session?.ready == true
                            ? '● Radio connected'
                            : '○ Radio offline',
                        style: TextStyle(
                          fontWeight: demo == null ? null : FontWeight.bold,
                          color: demo != null
                              ? Colors.amber
                              : session?.ready == true
                              ? Colors.lightGreen
                              : Colors.blueGrey.shade200,
                        ),
                      ),
                      Text(
                        demo == null
                            ? armStatus.label
                            : 'DEMO ${armStatus.label}',
                        key: const ValueKey('system-arm-status'),
                        style: TextStyle(
                          color: _armColor(armStatus.level),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      if (_useRelay)
                        const Text(
                          'Development relay',
                          style: TextStyle(color: Colors.amber),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  if (demo != null)
                    const Text(
                      'Simulated modules only. The key at the top right arms '
                      'and disarms the demo modules, never real ones.',
                      key: ValueKey('demo-note'),
                      style: TextStyle(color: Colors.amber),
                    ),
                  if (armStatus.error case final error?)
                    Text(
                      error,
                      key: const ValueKey('system-arm-error'),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                        fontWeight: FontWeight.w600,
                      ),
                    )
                  else if (demo == null)
                    Text(
                      session?.master.supported == true
                          ? 'Arm acknowledgements apply to this USB session. STOP / DISARM ALL is available in Fire and Scripts.'
                          : 'Remote arm state is unconfirmed. Arming and firing remain disabled.',
                    ),
                ],
              ),
            ),
            Expanded(
              child: ControllerNavigation(
                key: ObjectKey(session),
                selectedIndex: _section,
                onSelected: (index) => setState(() => _section = index),
                pages: [
                  _page('modules', [
                    Text(
                      'Command module',
                      style: Theme.of(context).textTheme.headlineLarge,
                    ),
                    const SizedBox(height: 8),
                    const Text('Module and cue dashboard'),
                    if (session?.ready != true) ...[
                      const SizedBox(height: 16),
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Connect your radio to discover modules and check continuity.',
                              ),
                              const SizedBox(height: 8),
                              FilledButton.icon(
                                onPressed: () =>
                                    setState(() => _section = kRadioSection),
                                icon: const Icon(Icons.usb),
                                label: const Text('Open radio connection'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    if (session != null) ...[
                      const SizedBox(height: 16),
                      Text(session.status),
                      FieldModulesPanel(
                        session: session,
                        script: _loadedScript,
                        focus: _moduleFocus,
                      ),
                    ],
                  ]),
                  _page('fire', [
                    Text(
                      'Manual fire',
                      style: Theme.of(context).textTheme.headlineLarge,
                    ),
                    const SizedBox(height: 8),
                    const Text('Select a module, arm, then tap a cue to fire'),
                    const SizedBox(height: 16),
                    if (session != null)
                      ManualFirePanel(session: session)
                    else
                      const Text(
                        'Manual fire requires a supported radio connection.',
                      ),
                  ]),
                  _page('scripts', [
                    ScriptsPanel(
                      session: session,
                      pickScript: widget.pickScript,
                      savedShows: widget.savedShows,
                      onPickingScriptChanged: _pickingScriptChanged,
                      onOpenRadio: () =>
                          setState(() => _section = kRadioSection),
                      onOpenChecklist: () => setState(() {
                        _showingLog = false;
                        _section = kChecklistSection;
                      }),
                      onScriptChanged: (script) =>
                          setState(() => _loadedScript = script),
                      onOpenModule: (focus) => setState(() {
                        _moduleFocus = focus;
                        _section = 0;
                      }),
                    ),
                  ]),
                  _page('checklist', [
                    Align(
                      alignment: Alignment.centerLeft,
                      child: SegmentedButton<bool>(
                        segments: const [
                          ButtonSegment(
                            value: false,
                            icon: Icon(Icons.checklist),
                            label: Text('Checklist'),
                          ),
                          ButtonSegment(
                            value: true,
                            icon: Icon(Icons.history),
                            label: Text('Show log'),
                          ),
                        ],
                        selected: {_showingLog},
                        onSelectionChanged: (chosen) =>
                            setState(() => _showingLog = chosen.single),
                      ),
                    ),
                    const SizedBox(height: 16),
                    if (_showingLog)
                      ShowLogPanel(
                        log: _log,
                        exportBlocked:
                            session != null &&
                            (session.master.armed.isNotEmpty ||
                                session.master.running ||
                                session.master.stopping),
                        onPickingFile: _pickingScriptChanged,
                      )
                    else
                      ChecklistPanel(
                        session: session,
                        script: _loadedScript,
                        onOpenRadio: () =>
                            setState(() => _section = kRadioSection),
                        onOpenScripts: () =>
                            setState(() => _section = kScriptsSection),
                        onOpenModule: (focus) => setState(() {
                          _moduleFocus = focus;
                          _section = 0;
                        }),
                      ),
                  ]),
                  connectionPage,
                  _page('interface', [
                    Text(
                      'Hardware status',
                      style: Theme.of(context).textTheme.headlineLarge,
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Physical switch, status LEDs and host heartbeat',
                    ),
                    const SizedBox(height: 16),
                    if (session != null)
                      CommandInterfacePanel(session: session)
                    else
                      const Text(
                        'Hardware status requires a supported radio connection.',
                      ),
                    const SizedBox(height: 16),
                    const Text('Hardware wiring and bench checks are pending.'),
                  ]),
                  _page('firmware', [
                    Text(
                      'Firmware',
                      style: Theme.of(context).textTheme.headlineLarge,
                    ),
                    const SizedBox(height: 8),
                    const Text('Update the radio, field modules and audio box'),
                    const SizedBox(height: 16),
                    if (demo != null)
                      const Text(
                        'Firmware updates and USB install are not available '
                        'in demo mode. Turn it off in Settings to use them.',
                      )
                    else if (session != null)
                      FirmwarePanel(
                        session: session,
                        onPickingFile: _pickingScriptChanged,
                      )
                    else
                      const Text('Connect the radio in Radio first.'),
                  ]),
                  _page('mesh', [MeshPanel(session: session)]),
                  _page('settings', [
                    Text(
                      'Settings',
                      style: Theme.of(context).textTheme.headlineLarge,
                    ),
                    const SizedBox(height: 8),
                    const Text('Saved on this device'),
                    const SizedBox(height: 16),
                    SettingsPanel(
                      session: session,
                      showLog: _log,
                      demoMode: demo != null,
                      onDemoModeChanged: _canChangeDemo ? _setDemo : null,
                    ),
                  ]),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
