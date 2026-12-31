import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, HttpClient, HttpClientResponse, HttpException, SocketException;
import 'package:crypto/crypto.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:file_selector/file_selector.dart';

import 'enrollment.dart';
import 'portkeeper.dart';

void main() => runApp(const PortKeeperApp());

class PortKeeperApp extends StatefulWidget {
  const PortKeeperApp({super.key});

  @override
  State<PortKeeperApp> createState() => _PortKeeperAppState();
}

class _PortKeeperAppState extends State<PortKeeperApp> with WidgetsBindingObserver {
  final mobileUpdates = MobileUpdateCheck();
  final dark = ValueNotifier<bool>(true);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(loadTheme());
    unawaited(mobileUpdates.checkUpdates());
  }
  Future<void> loadTheme() async {
    try {
      final value = await native.invokeMethod<bool>('loadDarkTheme');
      if (mounted) dark.value = value ?? true;
    } catch (_) { /* Default to dark theme. */ }
  }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(mobileUpdates.checkUpdates());
  }
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    mobileUpdates.dispose();
    dark.dispose();
    super.dispose();
  }
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: dark,
    builder: (context, enabled, _) => MaterialApp(
    themeMode: enabled ? ThemeMode.dark : ThemeMode.light,
    title: 'PortKeeper',
    theme: ThemeData(colorSchemeSeed: const Color(0xff246d68)),
    darkTheme: ThemeData(
      colorSchemeSeed: const Color(0xff64bcb1),
      brightness: Brightness.dark,
    ),
    home: Home(dark: dark, mobileUpdates: mobileUpdates),
  ));
}

Future<bool> confirm(
  BuildContext context,
  String title,
  String message,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Confirm'),
          ),
        ],
      ),
    ) ??
    false;

Widget serverTitle(BuildContext context, String title, String server) => Column(
  crossAxisAlignment: CrossAxisAlignment.start,
  mainAxisSize: MainAxisSize.min,
  children: [
    Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
    Text(server, maxLines: 1, overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.bodySmall),
  ],
);

class Input {
  const Input(
    this.label, {
    this.value = '',
    this.secret = false,
    this.lines = 1,
    this.helper,
    this.pickJson = false,
  });
  final String label;
  final String value;
  final bool secret;
  final int lines;
  final String? helper;
  final bool pickJson;
}

Future<List<String>?> ask(
  BuildContext context,
  String title,
  List<Input> inputs, {
  String? message,
  String? server,
}) => Navigator.push<List<String>>(
  context,
  MaterialPageRoute(builder: (_) => InputDialog(title, inputs, message, server: server)),
);

class InputDialog extends StatefulWidget {
  const InputDialog(this.title, this.inputs, this.message, {this.server, super.key});
  final String? server;
  final String title;
  final List<Input> inputs;
  final String? message;
  @override
  State<InputDialog> createState() => _InputDialogState();
}

class _InputDialogState extends State<InputDialog> {
  late final controllers = widget.inputs
      .map((i) => TextEditingController(text: i.value))
      .toList();
  Future<void> pickConfiguration(int index) async {
    try {
      final file = await openFile(acceptedTypeGroups: const [
        XTypeGroup(label: 'JSON configuration', extensions: ['json'], uniformTypeIdentifiers: ['public.json']),
      ]);
      if (file == null || !mounted) return;
      if (await file.length() > (60 << 10)) {
        throw const FormatException('Configuration file is too large.');
      }
      final bytes = await file.readAsBytes();
      if (bytes.length > (60 << 10)) {
        throw const FormatException('Configuration file is too large.');
      }
      final value = utf8.decode(bytes);
      if (mounted) controllers[index].text = value;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(displayError(e))),
        );
      }
    }
  }

  @override
  void dispose() {
    for (final c in controllers) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: widget.server == null ? Text(widget.title) : serverTitle(context, widget.title, widget.server!)),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (widget.message != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Text(widget.message!),
            ),
          for (var i = 0; i < widget.inputs.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (widget.inputs[i].pickJson)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.folder_open),
                        label: const Text('Choose JSON file'),
                        onPressed: () => pickConfiguration(i),
                      ),
                    ),
                  TextField(
                    controller: controllers[i],
                    obscureText: widget.inputs[i].secret,
                    maxLines: widget.inputs[i].lines,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: widget.inputs[i].label,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  if (widget.inputs[i].helper case final String helper)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(helper, style: Theme.of(context).textTheme.bodySmall),
                    ),
                ],
              ),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controllers.map((c) => c.text).toList()),
            child: const Text('Save'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    ),
  );
}

class EnrollmentDialog extends StatefulWidget {
  const EnrollmentDialog({super.key, this.previous, this.initialValues, this.failure, this.onContinue});
  final ServerProfile? previous;
  final List<String>? initialValues;
  final String? failure;
  final Future<bool> Function(List<String>, ValueChanged<String>)? onContinue;

  @override
  State<EnrollmentDialog> createState() => _EnrollmentDialogState();
}

class _EnrollmentDialogState extends State<EnrollmentDialog> {
  final fields = List.generate(13, (i) => TextEditingController(
    text: i == 3 ? '22' : i == 4 ? 'root' : '',
  ));
  @override
  void initState() {
    super.initState();
    submissionError = widget.failure;
    final initial = widget.initialValues;
    if (initial != null && initial.length == fields.length) {
      for (var i = 0; i < fields.length; i++) {
        fields[i].text = initial[i];
      }
      useKey = fields[7].text.isNotEmpty;
      verifyRelease = fields[12].text == 'true';
      openAdminPort = fields[9].text == 'true';
      openAdminPortManuallyEdited = true;
    }
    final previous = widget.previous;
    if (previous != null && initial == null) {
      fields[11].text = previous.releasePublicKey ?? '';
      verifyRelease = previous.verifyRelease;
      fields[0].text = previous.label;
      fields[1].text = previous.origin.toString();
      fields[2].text = previous.sshHost ?? previous.origin.host;
      fields[3].text = (previous.sshPort ?? 22).toString();
      httpsAddressManuallyEdited = true;
    } else if (initial != null) {
      final host = fields[2].text.trim();
      httpsAddressManuallyEdited = fields[1].text.trim().isNotEmpty &&
          host.isNotEmpty &&
          fields[1].text.trim() != suggestedAdminOrigin(host);
    }
    if (!httpsAddressManuallyEdited) _applySuggestedAddress();
    if (initial == null) {
      openAdminPort = _shouldOpenAdminPort(fields[1].text);
    }
  }
  bool httpsAddressManuallyEdited = false;
  bool openAdminPort = false;
  bool openAdminPortManuallyEdited = false;
  bool useKey = false;
  bool verifyRelease = false;
  bool showPassword = false;
  bool showKeyPassphrase = false;
  bool pickingKey = false;
  String? publicKeyFileName;
  int? publicKeyFileSize;
  String? publicKeyError;
  String? keyFileError;
  String? keyFileName;
  int? keyFileSize;
  String? submissionError;
  bool submitting = false;

  Future<void> submit() async {
    if (submitting) return;
    fields[1].text = normalizeHttpsAddress(fields[1].text);
    final result = fields.map((c) => c.text).toList();
    result[9] = openAdminPort.toString();
    result[12] = verifyRelease.toString();
    final callback = widget.onContinue;
    if (callback == null) {
      Navigator.pop(context, result);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() { submitting = true; submissionError = null; });
    try {
      final success = await Navigator.push<bool>(
        context,
        MaterialPageRoute(builder: (_) => EnrollmentProgress(
          run: (progress) => callback(result, progress),
        )),
      );
      if (success == true && mounted) Navigator.pop(context);
    } finally {
      for (var i = 6; i <= 8; i++) { result[i] = ''; }
      if (mounted) setState(() => submitting = false);
    }
  }

  String normalizeHttpsAddress(String value) {
    final address = value.trim();
    if (address.isEmpty) return address;
    if (RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(address)) {
      return address;
    }
    return 'https://$address';
  }

  bool _shouldOpenAdminPort(String address) {
    final uri = Uri.tryParse(normalizeHttpsAddress(address));
    if (uri == null || !uri.hasAuthority) return false;
    final host = uri.host.toLowerCase();
    return host != 'localhost' && host != '127.0.0.1' &&
        host != '::1' && host != '[::1]';
  }

  void _applySuggestedAddress() {
    final host = fields[2].text.trim();
    if (host.isEmpty) return;
    final suggestion = suggestedAdminOrigin(host);
    fields[1].value = TextEditingValue(
      text: suggestion,
      selection: TextSelection.collapsed(offset: suggestion.length),
    );
    if (!openAdminPortManuallyEdited) {
      openAdminPort = _shouldOpenAdminPort(suggestion);
    }
  }

  Future<void> pickKey({required bool publicKey}) async {
    setState(() {
      pickingKey = true;
      if (publicKey) { publicKeyError = null; } else { keyFileError = null; }
    });
    try {
      final file = await openFile();
      if (file == null || !mounted || (!publicKey && !useKey)) return;
      final size = await file.length();
      if (size > (publicKey ? 16384 : 65536)) {
        throw const FormatException('Key file is too large.');
      }
      final key = utf8.decode(await file.readAsBytes()).trim();
      if (publicKey) {
        if (key.isEmpty) throw const FormatException('Empty public key.');
        normalizeReleasePublicKey(key);
      } else if (!RegExp(r'^-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----').hasMatch(key)) {
        throw const FormatException('Select a PEM or OpenSSH private key file.');
      }
      if (!mounted || (!publicKey && !useKey)) return;
      setState(() {
        fields[publicKey ? 11 : 7].text = key;
        if (publicKey) {
          publicKeyFileName = file.name;
          publicKeyFileSize = size;
        } else {
          keyFileName = file.name;
          keyFileSize = size;
        }
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          if (publicKey) {
            publicKeyError = 'Could not read a valid PEM public key file.';
          } else {
            keyFileError = 'Could not read a valid private key file (maximum 64 KiB).';
          }
        });
      }
    } finally {
      if (mounted) setState(() => pickingKey = false);
    }
  }

  Widget keyInput({required bool publicKey}) {
    final index = publicKey ? 11 : 7;
    final name = publicKey ? publicKeyFileName : keyFileName;
    final size = publicKey ? publicKeyFileSize : keyFileSize;
    final error = publicKey ? publicKeyError : keyFileError;
    final label = publicKey ? 'Release signing public key (optional)' : 'SSH private key';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (name == null)
        field(index, label, lines: 4,
          hint: publicKey ? 'Default built-in key (optional)' : 'Paste private key',
          onChanged: (_) => setState(() {}),
          suffix: IconButton(
            tooltip: 'Select key file',
            onPressed: pickingKey ? null : () => pickKey(publicKey: publicKey),
            icon: const Icon(Icons.folder_open),
          ),
        )
      else
        InputDecorator(
          decoration: InputDecoration(labelText: label, border: const OutlineInputBorder()),
          child: Row(children: [
            const Icon(Icons.insert_drive_file_outlined),
            const SizedBox(width: 8),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name, overflow: TextOverflow.ellipsis),
              Text('$size bytes'),
            ])),
            IconButton(tooltip: 'Remove selected file', icon: const Icon(Icons.close),
              onPressed: () => setState(() {
                fields[index].clear();
                if (publicKey) {
                  publicKeyFileName = null;
                  publicKeyFileSize = null;
                  publicKeyError = null;
                } else {
                  keyFileName = null;
                  keyFileSize = null;
                  keyFileError = null;
                }
              })),
          ]),
        ),
      if (error != null) Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
    ]);
  }

  @override
  void dispose() {
    for (final field in fields) {
      field.dispose();
    }
    super.dispose();
  }

  Widget field(int index, String label, {
    String? hint,
    String? helper,
    bool secret = false,
    int lines = 1,
    Widget? suffix,
    TextInputType? keyboardType,
    ValueChanged<String>? onSubmitted,
    ValueChanged<String>? onChanged,
  }) => TextField(
    controller: fields[index],
    obscureText: secret,
    maxLines: lines,
    autocorrect: false,
    enableSuggestions: false,
    keyboardType: keyboardType,
    textCapitalization: TextCapitalization.none,
    onSubmitted: onSubmitted,
    onChanged: onChanged,
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      helperText: helper,
      helperMaxLines: 3,
      suffixIcon: suffix,
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !submitting,
    child: Scaffold(
    appBar: AppBar(title: Text(widget.previous == null ? 'Add server' : 'Re-enroll server')),
    body: SafeArea(child: ListView(
      padding: const EdgeInsets.all(16),
      children: [Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (submissionError != null)
          MaterialBanner(
            content: Text(submissionError!),
            actions: [TextButton(onPressed: () => setState(() => submissionError = null), child: const Text('Close'))],
          ),
        AbsorbPointer(absorbing: submitting, child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
        field(0, 'Server name', hint: 'My VPS'),
        field(
          2,
          'SSH host',
          hint: 'server.example.com',
          keyboardType: TextInputType.url,
          onChanged: (_) {
            if (!httpsAddressManuallyEdited) _applySuggestedAddress();
          },
        ),
        field(3, 'SSH port'),
        field(4, 'SSH username'),
        const SizedBox(height: 16),
        const Text('SSH authentication'),
        SegmentedButton<bool>(
          showSelectedIcon: false,
          style: const ButtonStyle(
            padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
          ),
          segments: const [
            ButtonSegment(value: false, label: Text('Password', maxLines: 1, softWrap: false)),
            ButtonSegment(value: true, label: Text('SSH key', maxLines: 1, softWrap: false)),
          ],
          selected: {useKey},
          onSelectionChanged: (selection) => setState(() {
            useKey = selection.single;
            if (useKey) {
              fields[6].clear();
            } else {
              fields[7].clear();
              keyFileName = null;
              keyFileSize = null;
              fields[8].clear();
            }
          }),
        ),
        if (!useKey)
          field(6, 'SSH password', secret: !showPassword,
            suffix: IconButton(
              tooltip: showPassword ? 'Hide password' : 'Show password',
              icon: Icon(showPassword ? Icons.visibility_off : Icons.visibility),
              onPressed: () => setState(() => showPassword = !showPassword),
            ),
          )
        else ...[
          const SizedBox(height: 12),
          keyInput(publicKey: false),
          const SizedBox(height: 8),
          field(8, 'Key passphrase (optional)', secret: !showKeyPassphrase, suffix: IconButton(
            tooltip: showKeyPassphrase ? 'Hide passphrase' : 'Show passphrase',
            icon: Icon(showKeyPassphrase ? Icons.visibility_off : Icons.visibility),
            onPressed: () => setState(() => showKeyPassphrase = !showKeyPassphrase),
          )),
        ],
        const SizedBox(height: 16),
        field(1, 'PortKeeper HTTPS address',
          hint: 'https://server.example.com:8083',
          keyboardType: TextInputType.url,
          onSubmitted: (value) => fields[1].text = normalizeHttpsAddress(value),
          onChanged: (value) {
            httpsAddressManuallyEdited = true;
            if (!openAdminPortManuallyEdited) {
              setState(() => openAdminPort = _shouldOpenAdminPort(value));
            }
          },
          helper: 'Suggested from SSH host; editable. https:// is added automatically if omitted.'),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: openAdminPort,
          onChanged: (value) => setState(() {
            openAdminPort = value;
            openAdminPortManuallyEdited = true;
          }),
          title: const Text('Open HTTPS port in UFW'),
          subtitle: const Text(
            'Allow direct Internet access to this address and port. '
            'Turn off when using Nginx or another reverse proxy.',
          ),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: fields[2].text.trim().isEmpty
                ? null
                : () {
                    httpsAddressManuallyEdited = false;
                    _applySuggestedAddress();
                    setState(() {});
                  },
            icon: const Icon(Icons.auto_fix_high),
            label: const Text('Reset to SSH host + default port (8083)'),
          ),
        ),
        ExpansionTile(
          title: const Text('Advanced settings'),
          initiallyExpanded: verifyRelease,
          children: [
            SwitchListTile(
              title: const Text('Verify release signature'),
              subtitle: const Text('Require a valid signature for installation and server updates.'),
              value: verifyRelease,
              onChanged: (value) => setState(() => verifyRelease = value),
            ),
            if (verifyRelease) keyInput(publicKey: true),
          ],
        ),
        const SizedBox(height: 12),
          ],
        )),
      ],
    )],
    )),
    bottomNavigationBar: SafeArea(child: Padding(
      padding: const EdgeInsets.all(16),
      child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
      TextButton(
        onPressed: submitting ? null : () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: pickingKey || submitting ? null : submit,
        child: const Text('Continue'),
      ),
    ]))),
  ));
}

class EnrollmentProgress extends StatefulWidget {
  const EnrollmentProgress({super.key, required this.run});
  final Future<bool> Function(ValueChanged<String>) run;

  @override
  State<EnrollmentProgress> createState() => _EnrollmentProgressState();
}

class _EnrollmentProgressState extends State<EnrollmentProgress> {
  final scroll = ScrollController();
  final steps = <String>['Preparing enrollment'];
  bool running = true;
  bool succeeded = false;
  String? failure;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(execute());
    });
  }

  void scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) {
        unawaited(scroll.animateTo(scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200), curve: Curves.easeOut));
      }
    });
  }

  Future<void> execute() async {
    try {
      final success = await widget.run((value) {
        if (!mounted || steps.last == value) return;
        setState(() => steps.add(value));
        scrollToEnd();
      });
      if (!mounted) return;
      setState(() {
        succeeded = success;
        if (!success) failure = 'Enrollment cancelled.';
      });
    } catch (e) {
      if (mounted) setState(() => failure = displayError(e));
    } finally {
      if (mounted) {
        setState(() => running = false);
        scrollToEnd();
      }
    }
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !running && !succeeded,
    child: Scaffold(
      appBar: AppBar(title: const Text('Server setup'), automaticallyImplyLeading: !running && !succeeded),
      body: SafeArea(child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (running) const LinearProgressIndicator(),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(running ? 'Setting up PortKeeper…' : succeeded ? 'Setup completed' : 'Setup stopped',
              style: Theme.of(context).textTheme.titleLarge),
          ),
          Expanded(child: ListView(
            controller: scroll,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            children: [
              for (var i = 0; i < steps.length; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    SizedBox(width: 24, height: 24, child:
                      i < steps.length - 1 || succeeded
                        ? const Icon(Icons.check_circle_outline, color: Colors.green)
                        : running
                          ? const Padding(padding: EdgeInsets.all(3), child: CircularProgressIndicator(strokeWidth: 2))
                          : Icon(Icons.error_outline, color: Theme.of(context).colorScheme.error)),
                    const SizedBox(width: 12),
                    Expanded(child: Text(steps[i], style: TextStyle(
                      color: i < steps.length - 1 || succeeded ? Colors.green : null,
                    ))),
                  ]),
                ),
              if (failure != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: SelectableText(failure!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ),
              if (succeeded)
                const ListTile(leading: Icon(Icons.check_circle, color: Colors.green),
                  title: Text('Server connected successfully')),
            ],
          )),
          if (!running)
            Padding(
              padding: const EdgeInsets.all(16),
              child: FilledButton(
                onPressed: () => Navigator.pop(context, succeeded),
                child: Text(succeeded ? 'Done' : 'Close'),
              ),
            ),
        ],
      )),
    ),
  );
}

class TLSProgress extends StatefulWidget {
  const TLSProgress({super.key, required this.run});
  final Future<void> Function(ValueChanged<String>) run;

  @override
  State<TLSProgress> createState() => _TLSProgressState();
}

class _TLSProgressState extends State<TLSProgress> {
  final scroll = ScrollController();
  final steps = <String>['Preparing TLS certificate change'];
  bool running = true;
  bool succeeded = false;
  String? failure;
  bool rolledBack = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(execute());
    });
  }

  void scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) {
        unawaited(scroll.animateTo(scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200), curve: Curves.easeOut));
      }
    });
  }

  Future<void> execute() async {
    try {
      await widget.run((value) {
        if (!mounted || steps.last == value) return;
        setState(() => steps.add(value));
        scrollToEnd();
      });
      if (!mounted) return;
      setState(() {
        succeeded = true;
      });
    } on TLSRolledBack catch (e) {
      if (mounted) setState(() { rolledBack = true; failure = e.message; });
    } catch (e) {
      if (mounted) setState(() => failure = displayError(e));
    } finally {
      if (mounted) {
        setState(() => running = false);
        scrollToEnd();
      }
    }
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !running && !succeeded,
    child: Scaffold(
      appBar: AppBar(title: const Text('TLS certificate change'), automaticallyImplyLeading: !running && !succeeded),
      body: SafeArea(child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (running) const LinearProgressIndicator(),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(running ? 'Updating TLS certificate…' : succeeded ? 'TLS update completed' : rolledBack ? 'Previous TLS settings restored' : 'TLS update not confirmed',
              style: Theme.of(context).textTheme.titleLarge),
          ),
          Expanded(child: ListView(
            controller: scroll,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            children: [
              for (var i = 0; i < steps.length; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    SizedBox(width: 24, height: 24, child:
                      i < steps.length - 1 || succeeded
                        ? const Icon(Icons.check_circle_outline, color: Colors.green)
                        : running
                          ? const Padding(padding: EdgeInsets.all(3), child: CircularProgressIndicator(strokeWidth: 2))
                          : Icon(rolledBack ? Icons.undo : Icons.error_outline, color: rolledBack ? Colors.orange : Theme.of(context).colorScheme.error)),
                    const SizedBox(width: 12),
                    Expanded(child: Text(steps[i], style: TextStyle(
                      color: i < steps.length - 1 || succeeded ? Colors.green : null,
                    ))),
                  ]),
                ),
              if (failure != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: SelectableText(failure!, style: TextStyle(color: rolledBack ? Colors.orange : Theme.of(context).colorScheme.error)),
                ),
              if (rolledBack)
                const ListTile(leading: Icon(Icons.undo, color: Colors.orange), title: Text('Rollback confirmed. Previous certificate retained.')),
              if (succeeded)
                const ListTile(leading: Icon(Icons.check_circle, color: Colors.green),
                  title: Text('New certificate confirmed and saved')),
            ],
          )),
          if (!running)
            Padding(
              padding: const EdgeInsets.all(16),
              child: FilledButton(
                onPressed: () => Navigator.pop(context, succeeded),
                child: Text(succeeded ? 'Done' : 'Close'),
              ),
            ),
        ],
      )),
    ),
  );
}

class Home extends StatefulWidget {
  const Home({super.key, this.dark, this.mobileUpdates});
  final MobileUpdateCheck? mobileUpdates;
  final ValueNotifier<bool>? dark;
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  List<ServerProfile> profiles = [];
  ServerProfile? selected;
  String? error;
  String? onboarding;
  bool loading = true;
  int tab = 0;
  final dismissedUpdates = <String>{};
  Map<ServerProfile, String> updateNotices = {};
  final serverStatuses = <String, Future<Json>>{};
  Timer? updateTimer;
  bool inspectingUpdates = false;
  bool refreshAfterInspection = false;
  bool appInForeground = true;

  Future<void> inspectUpdates() async {
    if (!mounted || !appInForeground || onboarding != null || profiles.isEmpty) return;
    if (inspectingUpdates) {
      refreshAfterInspection = true;
      return;
    }
    inspectingUpdates = true;
    try {
      final available = Map<ServerProfile, String>.of(updateNotices);
      final snapshot = List<ServerProfile>.of(profiles);
      final checks = {for (final profile in snapshot) profile.alias: checkServerStatus(profile)};
      setState(() => serverStatuses.addAll(checks));
      await Future.wait(snapshot.map((profile) async {
        try {
          final info = await checks[profile.alias]!;
          String? previous;
          for (final entry in available.entries) {
            if (entry.key.alias == profile.alias) previous = entry.value;
          }
          final update = retainedUpdate(info, previous == null ? null : {'available': previous});
          available.removeWhere((p, _) => p.alias == profile.alias);
          if (update != null) available[profile] = update['available'] as String;
        } catch (_) { /* Offline servers do not block discovery. */ }
      }));
      if (!mounted) return;
      setState(() => updateNotices = {
        for (final entry in available.entries)
          if (profiles.any((p) => p.alias == entry.key.alias))
            entry.key: entry.value,
      });
    } finally {
      inspectingUpdates = false;
      if (refreshAfterInspection && mounted) {
        refreshAfterInspection = false;
        unawaited(inspectUpdates());
      }
    }
  }

  @override
  void dispose() { WidgetsBinding.instance.removeObserver(this); updateTimer?.cancel(); super.dispose(); }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    appInForeground = state == AppLifecycleState.resumed;
    if (appInForeground) {
      unawaited(inspectUpdates());
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(reload().then((_) => inspectUpdates()));
    updateTimer = Timer.periodic(const Duration(seconds: 30), (_) => unawaited(inspectUpdates()));
  }

  Future<void> reload() async {
    try {
      final stored = await loadProfiles();
      final alias = await loadSelectedServer();
      if (!mounted) return;
      setState(() {
        profiles = stored;
        selected = stored.where((p) => p.alias == alias).firstOrNull ?? stored.firstOrNull;
        error = null;
      });
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> rememberSelection(ServerProfile? profile) async {
    if (mounted) setState(() => selected = profile);
    try {
      await saveSelectedServer(profile?.alias);
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    }
  }

  Future<void> add(bool install, {ServerProfile? previous}) async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute(builder: (_) => EnrollmentDialog(
        previous: previous,
        onContinue: (values, progress) => submitEnrollment(install, values, progress, previous: previous),
      )),
    );
  }

  Future<bool> submitEnrollment(bool install, List<String> values, ValueChanged<String> progress, {ServerProfile? previous}) async {
    setState(() {
      onboarding = 'Preparing enrollment';
      error = null;
    });
    try {
      if (values[0].trim().isEmpty) {
        throw const FormatException(
          'Enter a server name.',
        );
      }
      final verifyRelease = values[12] == 'true';
      final customKey = verifyRelease ? values[11].trim() : '';
      if (verifyRelease && customKey.isNotEmpty) {
        final digest = releaseKeyFingerprint(customKey);
        final accepted = await confirm(context, 'Verify release signing key',
          'SHA-256: $digest\n\nCompare with your trusted public key before continuing.');
        if (!accepted || !mounted) return false;
      }
      final host = values[2].trim();
      final sshPort = int.tryParse(values[3]) ?? 0;
      final fingerprint = await discoverSSHHostKey(
        host, sshPort, values[4].trim(),
      );
      if (!mounted) return false;
      final knownHosts = await loadKnownSSHHosts();
      if (!mounted) return false;
      final hostKey = sshHostKey(host, sshPort);
      final savedFingerprint = knownHosts[hostKey];
      if ((savedFingerprint != null && savedFingerprint != fingerprint) || profiles.any(
        (p) =>
            p.sshHost == host.toLowerCase() &&
            p.sshPort == sshPort &&
            p.sshFingerprint != fingerprint,
      )) {
        throw const FormatException(
          'The SSH fingerprint differs from the saved host. Verify an intentional host-key rotation before replacing the saved profile.',
        );
      }
      final knownHost = savedFingerprint == fingerprint || profiles.any(
        (p) => p.sshHost == host.toLowerCase() &&
            p.sshPort == sshPort && p.sshFingerprint == fingerprint,
      );
      if (!knownHost) {
        final trusted = await confirm(
          context,
          'Verify SSH server',
          'Host: $host:$sshPort\n\n$fingerprint\n\n'
          'Compare this fingerprint with the SSH host key fingerprint '
          'from your trusted server console before confirming. '
          'No SSH credentials have been sent.',
        );
        if (!trusted || !mounted) return false;
      }
      if (savedFingerprint == null) {
        knownHosts[hostKey] = fingerprint;
        await saveKnownSSHHosts(knownHosts);
      }
      if (!mounted) return false;
      final profile = await enroll(
        label: values[0].trim(),
        origin: verifiedOrigin(values[1]),
        host: host,
        sshPort: sshPort,
        user: values[4].trim(),
        fingerprint: fingerprint,
        password: values[6],
        privateKey: values[7].trim(),
        passphrase: values[8],
        openAdminPort: values[9] == 'true',
        release: install ? 'latest' : '',
        installerSHA256: '',
        releasePublicKey: customKey,
        verifyRelease: verifyRelease,
        progress: (value) {
          progress(value);
          if (mounted) setState(() => onboarding = value);
        },
      );
      if (previous != null && profile.serverID != previous.serverID) {
        try { await PortKeeperApi(profile).call('DELETE', 'devices/${profile.deviceID}'); } catch (_) { /* Recovery CLI can revoke an orphan. */ }
        await native.invokeMethod<bool>('keyDelete', {'alias': profile.alias});
        throw const FormatException('The server identity changed. Enroll it as a new server instead.');
      }
      if (previous != null) profile.favorites = {...previous.favorites};
      final next = [for (final p in profiles) if (p.alias == previous?.alias) profile else p, if (previous == null) profile];
      try {
        await saveProfiles(next);
      } catch (_) {
        try {
          await PortKeeperApi(profile)
              .call('DELETE', 'devices/${profile.deviceID}');
        } catch (_) {
          // Local recovery can remove an orphaned server registration.
        }
        try {
          await native.invokeMethod<bool>('keyDelete', {
            'alias': profile.alias,
          });
        } catch (_) {
          // The platform keeps the private key isolated.
        }
        rethrow;
      }
      if (previous != null) {
        try { await native.invokeMethod<bool>('keyDelete', {'alias': previous.alias}); } catch (_) { /* New profile is already saved. */ }
      }
      if (mounted) {
        setState(() {
          profiles = next;
          selected = profile;
          tab = 0;
        });
      }
      await rememberSelection(profile);
      return true;
    } finally {
      for (var i = 6; i <= 8; i++) {
        values[i] = '';
      }
      if (mounted) {
        setState(() => onboarding = null);
        unawaited(inspectUpdates());
      }
    }
  }

  Future<bool> remove(ServerProfile profile, BuildContext pageContext) async {
    if (!await confirm(
      pageContext,
      'Remove server profile?',
      'Remove this server configuration and device key from this phone? The server itself will not be changed. Revoke its device registration separately if needed.',
    ) || !mounted) {
      return false;
    }
    try {
      final next = profiles.where((p) => p.alias != profile.alias).toList();
      await saveProfiles(next);
      if (mounted) {
        setState(() {
          profiles = next;
          serverStatuses.remove(profile.alias);
          updateNotices.removeWhere((p, _) => p.alias == profile.alias);
          if (selected?.alias == profile.alias) selected = next.firstOrNull;
        });
      }
      await rememberSelection(selected);
      await native.invokeMethod<bool>('keyDelete', {'alias': profile.alias});
      return true;
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
      return !profiles.any((p) => p.alias == profile.alias);
    }
  }

  @override
  Widget build(BuildContext context) {
    final profile = selected;
    return Scaffold(
      appBar: AppBar(
        title: Row(children: [
          const CustomPaint(size: Size(30, 30), painter: PortKeeperLogoPainter()),
          const SizedBox(width: 8),
          if (tab == 0 && profile != null)
            Flexible(
              child: DropdownButton<ServerProfile>(
                value: profile,
                isExpanded: false,
                underline: const SizedBox.shrink(),
                items: profiles
                    .map(
                      (p) => DropdownMenuItem(
                        value: p,
                        child: Text(p.label, overflow: TextOverflow.ellipsis),
                      ),
                    )
                    .toList(),
                onChanged: onboarding != null
                    ? null
                    : (p) => unawaited(rememberSelection(p)),
              ),
            )
          else
            const Flexible(child: Text('PortKeeper', overflow: TextOverflow.ellipsis)),
        ]),
        actions: [
          if (tab == 1 || profile == null)
            IconButton(
              tooltip: 'Add server',
              onPressed: onboarding != null || loading ? null : () => add(true),
              icon: const Icon(Icons.add),
            ),
          IconButton(
            tooltip: 'Settings',
            icon: widget.mobileUpdates == null
                ? const Icon(Icons.settings_outlined)
                : AnimatedBuilder(
                    animation: widget.mobileUpdates!,
                    builder: (context, _) => MobileUpdateIcon(
                      icon: Icons.settings_outlined,
                      available: widget.mobileUpdates!.availableVersion != null,
                    ),
                  ),
            onPressed: () => Navigator.push<void>(context, MaterialPageRoute(builder: (_) => AppSettings(dark: widget.dark, updates: widget.mobileUpdates))),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            for (final entry in updateNotices.entries)
              if (!dismissedUpdates.contains('${entry.key.alias}:${entry.value}'))
                MaterialBanner(
                  leading: const Icon(Icons.system_update_alt, color: Colors.amber),
                  content: Text('${entry.key.label}: update ${entry.value} available'),
                  actions: [
                    TextButton(
                      onPressed: () async {
                        await Navigator.push(context, MaterialPageRoute<void>(
                          builder: (_) => ManagementPage(PortKeeperApi(entry.key), 'update'),
                        ));
                        if (mounted) await inspectUpdates();
                      },
                      child: const Text('View update'),
                    ),
                    IconButton(
                      tooltip: 'Dismiss',
                      onPressed: () => setState(() => dismissedUpdates.add('${entry.key.alias}:${entry.value}')),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
            if (error != null)
              MaterialBanner(
                content: Text(error!),
                actions: [
                  TextButton(
                    onPressed: () => setState(() => error = null),
                    child: const Text('Dismiss'),
                  ),
                ],
              ),
            if (onboarding != null)
              ListTile(
                leading: const CircularProgressIndicator(),
                title: Text(onboarding!),
              ),
            Expanded(
              child: loading
                  ? const Center(child: CircularProgressIndicator())
                  : tab == 1 || profile == null
                  ? RefreshIndicator(
                    onRefresh: () async {
                      await inspectUpdates();
                    },
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                      children: [
                        if (profiles.isEmpty)
                          const Padding(
                            padding: EdgeInsets.all(8),
                            child: Text('Add a server to begin.'),
                          ),
                        for (final p in profiles)
                          ProfileTile(
                            key: ValueKey(p.alias),
                            status: serverStatuses[p.alias],
                            onRefreshStatus: () { if (mounted) setState(() => serverStatuses[p.alias] = checkServerStatus(p)); },
                            profile: p,
                            onOpen: onboarding != null
                                ? null
                                : () async {
                                    unawaited(rememberSelection(p));
                                    await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => Scaffold(
                                      appBar: AppBar(title: Text(p.label)),
                                      body: SafeArea(child: ServerView(profile: p, advanced: true, saveFavorites: () async {}, onRemove: (pageContext) => remove(p, pageContext))),
                                    )));
                                    if (mounted && profiles.any((item) => item.alias == p.alias)) setState(() => serverStatuses[p.alias] = checkServerStatus(p));
                                  },
                            onReenroll: onboarding != null ? null : () => add(false, previous: p),
                          ),
                      ],
                    ),
                  )
                  : ServerView(
                      key: ValueKey('${profile.alias}:$tab'),
                      profile: profile,
                      advanced: false,
                      saveFavorites: () => saveProfiles(profiles),
                    ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: (index) => setState(() => tab = index),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.lock_open), label: 'Access'),
          NavigationDestination(
            icon: Icon(Icons.dns_outlined),
            label: 'Servers',
          ),
        ],
      ),
    );
  }
}

Future<Json> checkServerStatus(ServerProfile profile) async {
    final api = PortKeeperApi(profile);
    Json info;
    final grace = Stopwatch()..start();
    while (true) {
      try {
        info = await api.call('GET', 'info');
        break;
      } catch (e) {
        if (e is PortKeeperError && e.status == 401) rethrow;
        if (grace.elapsed >= const Duration(seconds: 10)) rethrow;
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
    if ((info['capabilities'] as List? ?? []).contains('updater')) {
      try {
        info['update'] = await api.call('GET', 'update/status');
      } catch (e) {
        info['update_error'] = displayError(e);
      }
    }
    return info;
  }


class ProfileTile extends StatefulWidget {
  const ProfileTile({
    super.key,
    required this.profile,
    this.status,
    this.onRefreshStatus,
    this.onOpen,
    this.onReenroll,
  });
  final ServerProfile profile;
  final Future<Json>? status;
  final VoidCallback? onRefreshStatus;
  final VoidCallback? onOpen;
  final VoidCallback? onReenroll;

  @override
  State<ProfileTile> createState() => _ProfileTileState();
}

// A transient check must not erase an already discovered release.
Json? retainedUpdate(Json info, Json? previous) {
  final update = info['update'];
  final installed = info['version'];
  bool newer(Object? value) {
    if (value is! String || installed is! String) return false;
    final pattern = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)$');
    final a = pattern.firstMatch(value);
    final b = pattern.firstMatch(installed);
    if (a == null || b == null) return false;
    for (var i = 1; i <= 3; i++) {
      final comparison = int.parse(a.group(i)!).compareTo(int.parse(b.group(i)!));
      if (comparison != 0) return comparison > 0;
    }
    return false;
  }
  if (update is Map && update['phase'] == 'current') return null;
  if (update is Map && {'available', 'failed', 'queued', 'checking', 'installing', 'recovering', 'rolled_back'}.contains(update['phase']) && newer(update['available'])) {
    return Map<String, dynamic>.from(update);
  }
  if (previous != null && newer(previous['available'])) return previous;
  return null;
}

class _ProfileTileState extends State<ProfileTile> {
  late Future<Json> fallbackStatus = checkServerStatus(widget.profile);
  Json? lastInfo;
  Object? lastFailure;
  Json? lastUpdate;
  Object? lastVersion;

  @override
  void didUpdateWidget(covariant ProfileTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profile.alias != widget.profile.alias) {
      lastInfo = null;
      lastFailure = null;
      lastUpdate = null;
      lastVersion = null;
      fallbackStatus = checkServerStatus(widget.profile);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Json>(
    future: widget.status ?? fallbackStatus,
    builder: (context, result) {
      if (result.connectionState == ConnectionState.done) {
        final fresh = result.data;
        if (fresh != null) {
          if (lastVersion != fresh['version'] || !fresh.containsKey('update_error')) {
            lastUpdate = fresh['update'] as Json?;
          }
          lastVersion = fresh['version'];
          lastInfo = fresh;
        }
        lastFailure = result.error;
      }
      final info = lastInfo;
      final failure = lastFailure;
      final denied = failure is PortKeeperError && failure.status == 401 && failure.code == 'invalid_device_signature';
      final update = lastUpdate;
      final available = update != null && update['phase'] == 'available'
          ? update['available']
          : null;
      return ListTile(
        title: Text(widget.profile.label),
        subtitle: Text(
          '${widget.profile.origin}\n${denied ? 'Device authorization rejected — re-enroll via SSH' : failure != null ? 'Offline or unavailable' : info?['version'] ?? 'Checking status'}'
          '${available == null ? '' : ' · Update $available available'}',
        ),
        onTap: widget.onOpen,
        leading: Tooltip(
          message: denied ? 'Device authorization rejected' : failure != null
              ? 'Server unavailable' : info != null ? 'Server available' : 'Checking server',
          child: Icon(Icons.circle, size: 12, color: denied ? Colors.amber
              : failure != null ? Colors.red : info != null ? Colors.green : Colors.grey),
        ),
        contentPadding: const EdgeInsets.only(left: 12, right: 4),
        horizontalTitleGap: 14,
        minLeadingWidth: 12,
        trailing: available == null && !(denied && widget.onReenroll != null) ? null : Row(mainAxisSize: MainAxisSize.min, children: [
          if (available != null)
            Tooltip(message: 'Update $available available',
              child: const Icon(Icons.system_update_alt, color: Colors.amber)),
          if (denied && widget.onReenroll != null)
            IconButton(
              tooltip: 'Re-enroll via SSH',
              onPressed: widget.onReenroll,
              icon: const Icon(Icons.key, color: Colors.amber),
            ),
        ]),
      );
    },
  );
}

class ServerView extends StatefulWidget {
  const ServerView({
    super.key,
    required this.profile,
    required this.advanced,
    required this.saveFavorites,
    this.onRemove,
  });
  final ServerProfile profile;
  final bool advanced;
  final Future<void> Function() saveFavorites;
  final Future<bool> Function(BuildContext)? onRemove;
  @override
  State<ServerView> createState() => _ServerViewState();
}

class _ServerViewState extends State<ServerView> with WidgetsBindingObserver {
  late final api = PortKeeperApi(widget.profile);
  Json portData = {};
  Json access = {};
  bool showMyIP = false;
  Json info = {};
  DateTime? clockSync;
  DateTime? serverClock;
  String? error;
  bool loading = true;
  bool busy = false;
  late final Timer ticker;
  bool foreground = true;
  bool resumePending = false;
  Future<void>? refreshInFlight;
  List<Json> get rules => objects(portData, 'rules');
  List<Json> get ports =>
      {for (final r in rules.reversed) r['port_id'] as String: r}.values
          .toList();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    foreground = WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!widget.advanced) setState(() {});
    });
    unawaited(recoverTLSAndRefresh());
  }

  Future<void> recoverTLSAndRefresh() async {
    if (widget.profile.pendingCertificate != null) {
      await operation(() async {
        await TLSRotation(api, widget.saveFavorites).confirmPending();
      }, reload: false);
      if (!mounted) return;
      if (widget.profile.pendingCertificate != null) {
        setState(() => loading = false);
        return;
      }
    }
    if (mounted) await refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ticker.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    foreground = state == AppLifecycleState.resumed;
    if (foreground) {
      resumePending = true;
      refreshOnResume();
    }
  }

  void refreshOnResume() {
    if (!mounted || !foreground || !resumePending || busy ||
        refreshInFlight != null || loading ||
        widget.profile.pendingCertificate != null) {
      return;
    }
    resumePending = false;
    unawaited(refresh());
  }

  Future<void> refresh() {
    final current = refreshInFlight;
    if (current != null) return current;
    final request = fetchAccess();
    refreshInFlight = request;
    return request.whenComplete(() {
      refreshInFlight = null;
      refreshOnResume();
    });
  }

  Future<void> fetchAccess() async {
    if (!foreground) {
      resumePending = true;
      if (mounted) setState(() => loading = false);
      return;
    }
    if (mounted) setState(() => error = null);
    for (var attempt = 0; attempt < 2; attempt++) {
    try {
      final result = await Future.wait([
        api.call('GET', 'ports'),
        if (!widget.advanced) api.call('GET', 'access'),
        api.call('GET', 'info'),
      ]);
      if (!mounted || !foreground || resumePending) return;
      setState(() {
        portData = result[0];
        info = result.last;
        error = null;
        if (!widget.advanced) {
          access = result[1];
          serverClock = DateTime.parse(access['server_time'] as String);
          clockSync = DateTime.now();
        }
      });
    } catch (e) {
      if (!mounted || !foreground || resumePending) return;
      if (attempt == 0 && (e is SocketException || e is HttpException ||
          e is TimeoutException)) {
        await Future<void>.delayed(const Duration(seconds: 1));
        if (!mounted || !foreground || resumePending) return;
        continue;
      }
      setState(() => error = displayError(e));
    } finally {
      if (mounted) setState(() => loading = false);
    }
    return;
    }
  }

  Future<void> operation(
    Future<void> Function() callback, {
    bool reload = true,
  }) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await callback();
      if (mounted && reload) await refresh();
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted) {
        setState(() => busy = false);
        refreshOnResume();
      }
    }
  }

  Duration remaining(int port) {
    final entry = objects(
      access,
      'entries',
    ).where((e) => e['port'] == port).firstOrNull;
    if (entry == null || serverClock == null || clockSync == null) {
      return Duration.zero;
    }
    return DateTime.parse(entry['expires_at'] as String)
        .difference(serverClock!.add(DateTime.now().difference(clockSync!)));
  }

  Future<void> showGrants(Json rule) async {
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => GrantsPage(api, rule['port'] as int),
      ),
    );
    if (mounted) await refresh();
  }

  Future<void> openService(Json rule) async {
    final path = rule['path'] as String? ?? '/';
    final uri = widget.profile.origin.replace(
      port: rule['port'] as int,
      path: path,
    );
    if (await native.invokeMethod<bool>('open', {'url': uri.toString()}) !=
        true) {
      throw const FormatException('No app could open the service URL.');
    }
  }

  Future<void> editPort([Json? rule]) async {
    final id = rule?['port_id'];
    final aliases = rule == null
        ? <Json>[{}]
        : rules.where((r) => r['port_id'] == id).toList();
    Json? registry;
    if (rule == null) {
      try {
        registry = await api.call('GET', 'clients');
      } catch (e) {
        if (mounted) setState(() => error = displayError(e));
        return;
      }
    }
    if (!mounted) return;
    final values = await ask(
      context,
      rule == null ? 'Add protected port' : 'Edit TCP ${rule['port']}',
      [
        if (rule == null) const Input('TCP port'),
        for (var i = 0; i < aliases.length; i++) ...[
          Input(
            aliases.length == 1 ? 'Service name / alias' : 'Service name / alias ${i + 1}',
            value: aliases[i]['service_name'] as String? ?? '',
          ),
          Input(
            aliases.length == 1 ? 'Service path (optional)' : 'Service path ${i + 1} (optional)',
            value: aliases[i]['path'] as String? ?? '/',
            helper: 'Appended after the service port when you tap Open in browser. Example: /admin opens https://host:8080/admin. Leave empty for the root path.',
          ),
          Input(
            aliases.length == 1 ? 'Permanent CIDRs (optional)' : 'Permanent CIDRs ${i + 1} (optional)',
            value: ((aliases[i]['allowed_networks'] as List?) ?? []).join('\n'),
            helper: 'One CIDR per line. Examples: 192.168.1.0/24 (network), 203.0.113.10/32 (single IPv4), 2001:db8::10/128 (single IPv6). Empty means no permanent access. Temporary access is separate.',
            lines: 3,
          ),

        ],
      ],
      message: rule == null ? null : 'Anyone with an enabled Legacy URL can open access. Legacy client IDs are self-asserted.',
    );
    if (values == null || !mounted) return;
    Set<String> initial = {};
    if (registry != null) {
      final all = objects(
        registry,
        'clients',
      ).where((c) => c['revoked'] != true).toList();
      if (all.isNotEmpty) {
        final picked = await showDialog<Set<String>>(
          context: context,
          builder: (context) => StatefulBuilder(
            builder: (context, update) => AlertDialog(
              title: const Text('Initial automation clients'),
              scrollable: true,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed: () => update(
                      () => initial = all.map((c) => c['id'] as String).toSet(),
                    ),
                    child: const Text('Add all active clients'),
                  ),
                  for (final client in all)
                    CheckboxListTile(
                      title: Text(client['name'] as String),
                      value: initial.contains(client['id']),
                      onChanged: (checked) => update(() {
                        if (checked == true) {
                          initial.add(client['id'] as String);
                        } else {
                          initial.remove(client['id']);
                        }
                      }),
                    ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, initial),
                  child: const Text('Create port'),
                ),
              ],
            ),
          ),
        );
        if (picked == null || !mounted) return;
        initial = picked;
      }
    }
    await operation(() async {
      final payload = <Json>[];
      var offset = 0;
      final port = rule == null
          ? int.tryParse(values[offset++])
          : rule['port'] as int;
      if (port == null || port < 1 || port > 65535) {
        throw const FormatException('Enter a TCP port from 1 to 65535.');
      }
      for (final alias in aliases) {
        payload.add({
          ...alias,
          'port': port,
          'service_name': values[offset++],
          'path': values[offset++],
          'allowed_networks': lines(values[offset++]),
        });
      }
      await api.call(
        rule == null ? 'POST' : 'PUT',
        rule == null ? 'ports' : 'ports/$id',
        body: {
          'revision': portData['revision'],
          'rules': payload,
          if (registry != null && initial.isNotEmpty) ...{
            'client_revision': registry['revision'],
            'initial_clients': initial.toList(),
          },
        },
      );
    });
  }

  Future<void> legacy(Json rule, {bool copyOnly = false}) async {
    await Navigator.push(context, MaterialPageRoute<void>(
      builder: (_) => LegacyLinksPage(api, rule['port_id'] as String, rule['port'] as int),
    ));
    if (mounted) await refresh();
  }

  Future<void> transfer(String action) async {
    await operation(() async {
      final current = await api.call('GET', 'transfer');
      if (!mounted) return;
      if (action == 'export') {
        final text = const JsonEncoder.withIndent('  ').convert({
          'format': 'portkeeper-settings',
          'version': 2,
          'config': current['config'],
        });
        if (await native.invokeMethod<bool>('share', {'text': text}) != true) {
          throw const FormatException('Could not share the configuration.');
        }
        return;
      }
      final input = await ask(
        context,
        'Import configuration',
        [const Input('Portable PortKeeper JSON', lines: 8, pickJson: true)],
        server: api.profile.label,
        message: 'Import replaces saved ports and settings. Existing matching Legacy aliases keep their GUIDs. Credentials and host-level listener settings stay separate.',
      );
      if (input == null || !mounted) return;
      if (utf8.encode(input.single).length > 60 << 10) {
        throw const FormatException('Configuration file is too large.');
      }
      final parsed = jsonDecode(input.single);
      if (parsed is! Json ||
          parsed['format'] != 'portkeeper-settings' ||
          parsed['version'] != 2 ||
          parsed['config'] is! Json) {
        throw const FormatException(
          'Choose a PortKeeper portable configuration version 2.',
        );
      }
      if (!await confirm(
        context,
        'Apply imported configuration?',
        'The server will immediately apply the imported firewall settings and protected ports.',
      )) {
        return;
      }
      await api.call(
        'PUT',
        'transfer',
        body: {'revision': current['revision'], 'config': parsed['config']},
      );
    });
  }

  Future<void> releasePolicy() async {
    await operation(() async {
      final policy = await api.call('GET', 'update/policy');
      if (!mounted) return;
      var verify = policy['verify_signature'] == true;
      final key = TextEditingController();
      try {
        final approved = await showDialog<bool>(
          context: context,
          builder: (context) => StatefulBuilder(builder: (context, change) => AlertDialog(
            title: serverTitle(context, 'Release signature verification', api.profile.label),
            content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
              SwitchListTile(title: const Text('Verify update signatures'), value: verify, onChanged: (v) => change(() => verify = v)),
              SelectableText('Current fingerprint: ${policy['fingerprint'] ?? '—'}'),
              TextField(controller: key, maxLines: 4, decoration: InputDecoration(labelText: 'New public key (optional)', suffixIcon: IconButton(icon: const Icon(Icons.folder_open), onPressed: () async {
                final file = await openFile();
                if (file != null && await file.length() <= 16384) {
                  key.text = await file.readAsString();
                }
              }))),
            ])),
            actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Save'))],
          )),
        );
        if (approved != true || !mounted) return;
        final pem = key.text.trim().isEmpty ? '' : normalizeReleasePublicKey(key.text);
        if (!await confirm(context, 'Confirm release policy', '${verify ? 'Signature verification enabled' : 'Signature verification disabled'}.${pem.isEmpty ? '' : '\nNew key SHA-256: ${releaseKeyFingerprint(pem)}'}')) return;
        await api.call('POST', 'update/policy', body: {'verify_signature': verify, if (pem.isNotEmpty) 'public_key': pem});
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Policy change queued on server')));
      } finally {
        key.dispose();
      }
    });
  }

  Future<void> administratorPassword() async {
    await operation(() async {
      final values = await ask(context, 'Administrator password', const [
        Input('New password', secret: true),
        Input('Confirm new password', secret: true),
      ], server: api.profile.label, message: 'Use at least 12 characters. All browser sessions will be signed out.');
      if (values == null || !mounted) return;
      if (values[0] != values[1] || values[0].length < 12) {
        throw const FormatException('Passwords must match and contain at least 12 characters.');
      }
      await api.call('POST', 'password', body: {'new_password': values[0]});
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Administrator password changed')),
        );
      }
    });
  }

  Future<void> tlsCertificates() async {
    await operation(() async {
      final rotation = TLSRotation(api, widget.saveFavorites);
      if (widget.profile.pendingCertificate != null) {
        await Navigator.push<bool>(context, MaterialPageRoute<bool>(
          builder: (_) => TLSProgress(run: (progress) => rotation.confirmPending(progress: progress)),
        ));
        return;
      }
      final result = await api.call('GET', 'settings');
      if (!mounted) return;
      final admin = (result['config'] as Json)['admin'] as Json;
      if (admin['https'] != true) {
        throw const FormatException('Direct HTTPS must be enabled on the server.');
      }
      final values = await ask(context, 'TLS certificates', [
        Input('Certificate file', value: admin['tls_cert_file'] as String? ?? ''),
        Input('Private key file', value: admin['tls_key_file'] as String? ?? ''),
      ], server: api.profile.label, message: 'Absolute paths on the server. Use separate files from the current certificate and key so rollback remains possible.');
      if (values == null || !mounted) return;
      final cert = values[0].trim();
      final key = values[1].trim();
      if (!cert.startsWith('/') || !key.startsWith('/')) {
        throw const FormatException('Enter absolute server file paths.');
      }
      if (cert == admin['tls_cert_file'] || key == admin['tls_key_file']) {
        throw const FormatException('Use new certificate and key paths for safe rollback.');
      }
      final approved = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Restart PortKeeper?'),
          content: const Text('Applying TLS certificate changes restarts PortKeeper. The connection will be temporarily unavailable. Without confirmation within 60 seconds the server will attempt to restore the previous TLS settings.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('OK')),
          ],
        ),
      );
      if (approved != true || !mounted) return;
      await Navigator.push<bool>(context, MaterialPageRoute<bool>(
        builder: (_) => TLSProgress(run: (progress) => rotation.apply(cert, key, progress: progress)),
      ));
    });
  }

  Future<void> settings() async {
    await operation(() async {
      final result = await api.call('GET', 'settings');
      if (!mounted) return;
      final config = result['config'] as Json;
      final firewall = config['firewall'] as Json? ?? {};
      final admin = config['admin'] as Json;
      final values = await ask(
        context,
        'Server settings',
        [
          Input(
            'Public API URL',
            value: config['public_base_url'] as String? ?? '',
          ),
          Input(
            'Default TTL (for example 24h)',
            value: config['default_ttl'] as String,
          ),
          Input(
            'Rate limit requests',
            value: config['rate_limit_requests'].toString(),
          ),
          Input(
            'Rate limit window',
            value: config['rate_limit_window'] as String,
          ),
          Input(
            'Trusted proxy CIDRs',
            value: (config['trusted_proxies'] as List? ?? []).join('\n'),
            helper: 'One trusted proxy CIDR per line. Local Nginx: 127.0.0.1/32 or ::1/128, depending on the backend connection. In the Nginx location block add:\n'
                r'proxy_set_header X-Real-IP $remote_addr;'
                '\nRestrict backend access to the trusted proxy. Only trust proxies you control. Empty ignores X-Real-IP.',
            lines: 3,
          ),
          Input(
            'Protected interfaces',
            value: (firewall['protected_interfaces'] as List? ?? []).join(', '),
            helper: 'Comma-separated interface names, for example eth0, ens3. Enter on one line. Empty applies the default interface policy.',
          ),
        ],
        server: api.profile.label,
        message:
            'API listener ${config['listen_addr']}\n'
            'Admin listener ${admin['listen_addr']} · Direct HTTPS ${admin['https'] == true ? 'enabled' : 'disabled'}\n'
            'State file ${config['state_file']}',
      );
      if (values == null || !mounted) return;
      final candidates = <String, dynamic>{
        'public_base_url': values[0].trim(),
        'default_ttl': values[1].trim(),
        'rate_limit_requests': int.tryParse(values[2]) ?? -1,
        'rate_limit_window': values[3].trim(),
        'trusted_proxies': lines(values[4]),
      };
      final changes = <String, dynamic>{};
      for (final entry in candidates.entries) {
        final previous = config[entry.key] ??
            (entry.key == 'trusted_proxies' ? [] : '');
        if (jsonEncode(previous) != jsonEncode(entry.value)) {
          changes[entry.key] = entry.value;
        }
      }
      final interfaces = values[5].split(',').map((v) => v.trim()).where((v) => v.isNotEmpty).toList();
      if (jsonEncode(firewall['protected_interfaces'] ?? []) != jsonEncode(interfaces)) {
        changes['firewall'] = {'protected_interfaces': interfaces};
      }
      if (changes.isEmpty) return;
      await api.call(
        'PATCH',
        'settings',
        body: {'revision': result['revision'], 'config': changes},
      );
    });
  }

  Future<void> openManagement(String section) async {
    await Navigator.push(context, MaterialPageRoute<void>(
      builder: (_) => ManagementPage(api, section),
    ));
    if (mounted && section == 'update') await refresh();
  }

  Widget adminItem(IconData icon, String title, String subtitle, Future<void> Function() action) => Material(
    key: ValueKey(title),
    type: MaterialType.transparency,
    child: ListTile(
    leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
    title: Text(title),
    subtitle: Text(subtitle),
    trailing: const Icon(Icons.chevron_right),
    enabled: !busy,
    onTap: busy ? null : action,
    ),
  );

  Future<void> removeLocalProfile() async {
    if (busy || widget.onRemove == null) return;
    setState(() => busy = true);
    try {
      final removed = await widget.onRemove!(context);
      if (mounted && removed) Navigator.pop(context);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget adminGroup(String title, List<Widget> items) => Padding(
    padding: const EdgeInsets.only(top: 20),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.only(left: 8, bottom: 8),
        child: Text(title, style: Theme.of(context).textTheme.labelMedium),
      ),
      Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        child: Column(children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const Divider(height: 1, indent: 56),
            items[i],
          ],
        ]),
      ),
    ]),
  );

  @override
  Widget build(BuildContext context) {
    if (loading) return const Center(child: CircularProgressIndicator());
    final sorted = [...ports]..sort((a, b) => (a['port'] as int).compareTo(b['port'] as int));
    return RefreshIndicator(
      onRefresh: refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        children: [
          if (widget.advanced)
            SizedBox(height: 4, child: busy ? const LinearProgressIndicator() : null)
          else if (busy) const LinearProgressIndicator(),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (!widget.advanced)
            Row(children: [
              Expanded(child: Row(children: [
                Flexible(child: Text('My IP: ${showMyIP ? access['ip'] ?? 'unavailable' : '••••••••'}', style: Theme.of(context).textTheme.bodySmall)),
                IconButton(
                  tooltip: showMyIP ? 'Hide my IP' : 'Show my IP',
                  onPressed: () => setState(() => showMyIP = !showMyIP),
                  icon: Icon(showMyIP ? Icons.visibility : Icons.visibility_off, size: 18),
                  visualDensity: VisualDensity.compact,
                ),
              ])),
              IconButton(tooltip: 'Add protected port', onPressed: busy ? null : () => editPort(), icon: const Icon(Icons.add)),
            ]),
          if (widget.advanced) ...[
            Text('Administration', style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 4),
            Row(children: [
              Icon(Icons.circle, size: 9, color: error == null && info.isNotEmpty ? Colors.green : Colors.grey),
              const SizedBox(width: 8),
              Text(error == null && info.isNotEmpty ? 'Online · ${info['version'] ?? '—'}' : 'Server unavailable'),
            ]),
            adminGroup('SERVER', [
              adminItem(Icons.settings_outlined, 'Settings', 'Network, security and access defaults', settings),
              adminItem(Icons.people_outline, 'Automation clients', 'Clients and port permissions', () async {
                await Navigator.push(context, MaterialPageRoute<void>(
                  builder: (_) => RegistryPage(api, ports, portData['public_base_url'] as String? ?? ''),
                ));
              }),
              if ((info['capabilities'] as List? ?? []).contains('updater'))
                adminItem(Icons.system_update_alt, 'Server update',
                  (info['update'] is Map && info['update']['phase'] == 'available')
                    ? 'Update ${info['update']['available']} available' : 'Version and software updates',
                  () => openManagement('update')),
            ]),
            adminGroup('CONFIGURATION', [
              adminItem(Icons.upload_file, 'Export configuration', 'Export to JSON', () => transfer('export')),
              adminItem(Icons.download, 'Import configuration', 'Import from JSON', () => transfer('import')),
            ]),
            adminGroup('SECURITY & ACCESS', [
              adminItem(Icons.smartphone, 'Devices', 'Authorized administrator devices', () => openManagement('devices')),
              adminItem(Icons.assignment_outlined, 'Audit', 'Access and activity history', () => openManagement('audit')),
              if ((info['capabilities'] as List? ?? []).contains('admin_password'))
                adminItem(Icons.password, 'Administrator password', 'Change browser administrator password', administratorPassword),
              if ((info['capabilities'] as List? ?? []).contains('updater'))
                adminItem(Icons.verified_user_outlined, 'Release signature verification', 'Default update verification and public key', releasePolicy),
              adminItem(Icons.lock_outline, 'TLS certificates', widget.profile.pendingCertificate != null ? 'Pending confirmation · tap to retry' : 'Certificate and private key paths', tlsCertificates),
            ]),
            if (widget.onRemove != null) ...[
              const SizedBox(height: 24),
              const Divider(),
              const SizedBox(height: 12),
              Text('LOCAL PROFILE', style: Theme.of(context).textTheme.labelMedium),
              const SizedBox(height: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error, foregroundColor: Theme.of(context).colorScheme.onError),
                onPressed: busy ? null : removeLocalProfile,
                icon: const Icon(Icons.delete_outline),
                label: const Text('Remove server'),
              ),
              const Text('Removes this server from this app only.'),
            ],
          ],
          if (!widget.advanced && sorted.isEmpty && error == null)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('No protected ports configured.'),
            ),
          if (!widget.advanced)
          for (final port in sorted)
            Card(
              margin: const EdgeInsets.only(bottom: 6),
              child: ListTile(
                dense: true,
                contentPadding: const EdgeInsets.only(left: 12, right: 4),
                title: Text((port['service_name'] as String? ?? '').isEmpty
                    ? 'TCP ${port['port']}' : port['service_name'] as String),
                subtitle: Text(
                  port['paused'] == true
                    ? 'TCP ${port['port']} · Paused'
                    : remaining(port['port'] as int).inSeconds > 0
                      ? 'TCP ${port['port']} · ${remaining(port['port'] as int).toString().split('.').first}'
                      : 'TCP ${port['port']} · No temporary access',
                  style: TextStyle(color: port['paused'] == true
                    ? Colors.amber
                    : remaining(port['port'] as int).inSeconds > 0 ? Colors.green : null),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (port['paused'] != true)
                      IconButton(
                        tooltip: 'Open or renew access for my IP',
                        onPressed: busy ? null : () => operation(() async {
                          await api.call('POST', 'access', body: {'port': port['port']});
                        }),
                        icon: const Icon(Icons.refresh),
                      ),
                    PopupMenuButton<String>(
                      enabled: !busy,
                      tooltip: 'More actions',
                      onSelected: (action) async {
                        switch (action) {
                          case 'pause':
                            await operation(() async {
                              final aliases = rules.where((r) => r['port_id'] == port['port_id']).toList();
                              if (aliases.isEmpty) throw const FormatException('Port aliases not found.');
                              await api.call('PUT', 'ports/${port['port_id']}', body: {
                                'revision': portData['revision'],
                                'rules': aliases.map((alias) => {...alias, 'paused': true}).toList(),
                              });
                            });
                          case 'unpause':
                            await operation(() async {
                              final aliases = rules.where((r) => r['port_id'] == port['port_id']).toList();
                              if (aliases.isEmpty) throw const FormatException('Port aliases not found.');
                              await api.call('PUT', 'ports/${port['port_id']}', body: {
                                'revision': portData['revision'],
                                'rules': aliases.map((alias) => {...alias, 'paused': false}).toList(),
                              });
                            });
                          case 'grants': await showGrants(port);
                          case 'open': await operation(() => openService(port), reload: false);
                          case 'edit': await editPort(port);
                          case 'legacy': await legacy(port);
                          case 'delete':
                            if (!await confirm(context, 'Delete protected port?',
                              'This removes all PortKeeper aliases and protection for this TCP port.') || !mounted) {
                              return;
                            }
                            await operation(() async {
                              await api.call('DELETE', 'ports/${port['port_id']}', body: {'revision': portData['revision']});
                            });
                        }
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: port['paused'] == true ? 'unpause' : 'pause',
                          child: Text(port['paused'] == true ? 'Unpause' : 'Pause'),
                        ),
                        const PopupMenuItem(value: 'edit', child: Text('Edit')),
                        const PopupMenuItem(value: 'open', child: Text('Open in browser')),
                        const PopupMenuItem(value: 'legacy', child: Text('Legacy links')),
                        const PopupMenuItem(value: 'grants', child: Text('Temporary access')),
                        PopupMenuItem(value: 'delete', child: Text('Delete', style: TextStyle(color: Theme.of(context).colorScheme.error))),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

String formatMobileDate(Object? value) {
  final date = value is DateTime
      ? value.toLocal()
      : DateTime.tryParse(value?.toString() ?? '')?.toLocal();
  if (date == null) return '—';
  String pad(int n) => n.toString().padLeft(2, '0');
  return '${pad(date.day)}.${pad(date.month)}.${date.year.toString().padLeft(4, '0')} '
      '${pad(date.hour)}:${pad(date.minute)}:${pad(date.second)}';
}

List<String> lines(String value) =>
    value.split('\n').map((v) => v.trim()).where((v) => v.isNotEmpty).toList();

class GrantsPage extends StatefulWidget {
  const GrantsPage(this.api, this.port, {super.key});
  final PortKeeperApi api;
  final int port;
  @override
  State<GrantsPage> createState() => _GrantsPageState();
}

class _GrantsPageState extends State<GrantsPage> {
  Json data = {};
  String? notice;
  String? error;
  bool busy = true;
  String get route => 'grants/${widget.port}';

  @override
  void initState() {
    super.initState();
    unawaited(run());
  }

  Future<void> run([Future<void> Function()? mutation]) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (mutation != null) await mutation();
      final result = await widget.api.call('GET', route);
      if (mounted) setState(() => data = result);
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> grant() async {
    final max = data['max_ttl_seconds'] as int? ?? 0;
    final maxHours = max ~/ 3600;
    final values = await ask(
      context,
      'Add IP',
      [
        const Input('Single IPv4 or IPv6 address'),
        Input('Duration in hours (0 for server default)', value: '24'),
        const Input('Comment (optional)'),
      ],
      message:
          'Anyone sharing this IP can use the port. Enter 0 for server default or 1–$maxHours hours.',
    );
    if (values == null || !mounted) return;
    final ip = values[0].trim();
    final hours = int.tryParse(values[1].trim());
    if (!validTargetIP(ip) ||
        (hours == null || hours < 0 || hours > maxHours) ||
        values[2].length > 256) {
      setState(
        () => error = 'Enter a single unicast IP, an allowed duration and a comment up to 256 characters.',
      );
      return;
    }
    if (!await confirm(
          context,
          'Grant access?',
          'Open TCP ${widget.port} for $ip?',
        ) ||
        !mounted) {
      return;
    }
    await run(() async {
      final result = await widget.api.call(
        'POST',
        route,
        body: {'ip': ip, 'ttl_seconds': hours * 3600, 'comment': values[2]},
      );
      if (mounted) {
        setState(
          () => notice =
              'Access expires ${formatMobileDate(result['expires_at'])}.',
        );
      }
    });
  }

  Future<void> update(String target, bool revoke) async {
    if (!await confirm(
          context,
          revoke ? 'Revoke temporary access?' : 'Renew temporary access?',
          revoke
              ? 'Remove the temporary port and IP pair for $target? Permanent CIDRs still apply.'
              : 'Extend temporary access for $target to at least 24 hours from now?',
        ) ||
        !mounted) {
      return;
    }
    await run(() async {
      final result = await widget.api.call(
        revoke ? 'DELETE' : 'POST',
        revoke ? route : '$route/renew',
        body: {'ip': target, if (!revoke) 'ttl_seconds': 86400},
      );
      if (!mounted) return;
      setState(
        () => notice = revoke
            ? 'Temporary access revoked.'
            : 'Access expires ${formatMobileDate(result['expires_at'])}.',
      );
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text('Temporary access · TCP ${widget.port}')),
    body: SafeArea(
      child: RefreshIndicator(
        onRefresh: () async { if (!busy) await run(); },
        child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        children: [
          if (busy) const LinearProgressIndicator(),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (notice != null) Text(notice!),
          Row(children: [
            Expanded(child: Text('Allowed IP addresses', style: Theme.of(context).textTheme.titleMedium)),
            IconButton(tooltip: 'Add IP', onPressed: busy ? null : grant, icon: const Icon(Icons.add)),
          ]),
          const SizedBox(height: 8),
          if (!busy && error == null && objects(data, 'entries').isEmpty)
            const Text('No active grants.'),
          for (final entry in objects(data, 'entries'))
            Card(
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Expanded(child: Text(entry['ip'] as String, style: Theme.of(context).textTheme.titleMedium)),
                      IconButton(tooltip: 'Renew for 24 hours', onPressed: busy ? null : () => update(entry['ip'] as String, false), icon: const Icon(Icons.refresh)),
                      IconButton(tooltip: 'Revoke access', onPressed: busy ? null : () => update(entry['ip'] as String, true), icon: Icon(Icons.delete_outline, color: Theme.of(context).colorScheme.error)),
                    ]),
                    Text(
                      'Expires ${formatMobileDate(entry['expires_at'])}',
                    ),
                    if (entry['comment'] case final String comment)
                      Text(comment),

                  ],
                ),
              ),
            ),
        ],
        ),
      ),
    ),
  );
}

class RegistryPage extends StatefulWidget {
  const RegistryPage(this.api, this.ports, this.publicOrigin, {super.key});
  final PortKeeperApi api;
  final List<Json> ports;
  final String publicOrigin;
  @override
  State<RegistryPage> createState() => _RegistryPageState();
}

class _RegistryPageState extends State<RegistryPage> {
  Json registry = {};
  Json? selected;
  String? port;
  String? error;
  bool busy = true;
  bool byPort = false;
  final name = TextEditingController();
  Set<String> checked = {};
  List<Json> get clients =>
      objects(registry, 'clients').where((c) => c['revoked'] != true).toList();

  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  void pick(Json? item) {
    selected = item;
    name.text = item?['name'] as String? ?? '';
    checked = (item?['ports'] as List? ?? []).cast<String>().toSet();
  }

  void pickPort(String? id) {
    port = id;
    checked = {
      for (final c in clients)
        if ((c['ports'] as List).contains(id)) c['id'] as String,
    };
  }

  Future<void> load([String? clientID]) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await widget.api.call('GET', 'clients');
      if (!mounted) return;
      setState(() {
        registry = result;
        if (byPort) {
          pickPort(port);
        } else {
          final id = clientID ?? selected?['id'];
          pick(clients.where((c) => c['id'] == id).firstOrNull);
        }
      });
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> change(String action) async {
    if (registry['revision'] == null) return;
    final client = selected;
    if (action != 'save' &&
        !await confirm(
          context,
          action == 'rotate' ? 'Rotate secret for ${client?['name']}?' : 'Revoke ${client?['name']}?',
          action == 'rotate'
              ? 'The current secret will stop working immediately. All scripts and curl configurations using it must be updated with the new secret. Existing temporary IP grants remain valid until expiry.'
              : 'This client will lose authorization immediately. Existing temporary IP grants remain valid until expiry.',
        )) {
      return;
    }
    if (!mounted) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final body = <String, dynamic>{'revision': registry['revision']};
      if (byPort) {
        await widget.api.call(
          'PUT',
          'ports/$port/clients',
          body: {...body, 'clients': checked.toList()},
        );
        if (mounted) await load();
        return;
      }
      final id = client?['id'];
      final endpoint = id == null ? 'clients' : 'clients/$id';
      Json result;
      if (action == 'save') {
        result = await widget.api.call(
          id == null ? 'POST' : 'PUT',
          endpoint,
          body: {...body, 'name': name.text, 'ports': checked.toList()},
        );
      } else {
        result = await widget.api.call(
          action == 'rotate' ? 'POST' : 'DELETE',
          action == 'rotate' ? '$endpoint/rotate' : endpoint,
          body: body,
        );
      }
      if (!mounted) return;
      final current = result['client'] as Json;
      if (result['secret'] case final String secret) {
        await showDialog<void>(
          context: context,
          builder: (_) => CredentialDialog(
            current,
            secret,
            widget.ports,
            widget.publicOrigin,
          ),
        );
      }
      if (mounted) await load(current['id'] as String);
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> editPermissions({Json? client, String? portID}) async {
    if (busy || registry['revision'] == null) return;
    final editingPort = portID != null;
    final available = editingPort ? clients : widget.ports;
    final itemKey = editingPort ? 'id' : 'port_id';
    final draft = editingPort
        ? <String>{for (final item in clients) if ((item['ports'] as List).contains(portID)) item['id'] as String}
        : (client?['ports'] as List? ?? []).cast<String>().toSet();
    var draftName = client?['name'] as String? ?? '';
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (context) => StatefulBuilder(
        builder: (context, update) => Scaffold(
          appBar: AppBar(title: serverTitle(context, editingPort ? 'Edit clients' : client == null ? 'Add client' : 'Edit client', widget.api.profile.label)),
          body: SafeArea(child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (!editingPort)
                TextFormField(
                  initialValue: draftName,
                  maxLength: 120,
                  decoration: const InputDecoration(labelText: 'Client name'),
                  onChanged: (value) => update(() => draftName = value),
                ),
              Text(editingPort ? 'Allowed clients' : 'Allowed ports'),
              TextButton(
                onPressed: () => update(() => draft.addAll(available.map((item) => item[itemKey] as String))),
                child: const Text('Select all'),
              ),
              for (final item in available)
                CheckboxListTile(
                  title: Text(editingPort ? item['name'] as String : '${item['service_name'] ?? ''} · TCP ${item['port']}'),
                  value: draft.contains(item[itemKey]),
                  onChanged: (value) => update(() {
                    final id = item[itemKey] as String;
                    if (value == true) { draft.add(id); } else { draft.remove(id); }
                  }),
                ),
              FilledButton(
                onPressed: editingPort || draftName.trim().isNotEmpty ? () => Navigator.pop(context, true) : null,
                child: const Text('Save'),
              ),
              TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
            ],
          )),
        ),
      )),
    );
    if (saved != true || !mounted) return;
    setState(() {
      if (editingPort) {
        pickPort(portID);
      } else {
        pick(client);
        name.text = draftName.trim();
      }
      checked = draft;
    });
    await change('save');
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: serverTitle(context, 'Automation clients', widget.api.profile.label)),
    body: SafeArea(
      child: RefreshIndicator(
        onRefresh: () async { if (!busy) await load(); },
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(16),
          children: [
            if (busy) const LinearProgressIndicator(),
            if (error != null)
              Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            SegmentedButton<bool>(
              segments: const [ButtonSegment(value: false, label: Text('Clients')), ButtonSegment(value: true, label: Text('By port'))],
              selected: {byPort},
              onSelectionChanged: busy ? null : (values) => setState(() => byPort = values.single),
            ),
            if (!byPort) ...[
              Row(children: [
                const Expanded(child: Text('Clients')),
                IconButton(tooltip: 'Add client', onPressed: busy ? null : () => editPermissions(), icon: const Icon(Icons.add)),
              ]),
              if (clients.isEmpty && !busy) const Text('No automation clients'),
              for (final client in clients)
                Card(child: ListTile(
                  title: Text(client['name'] as String),
                  subtitle: Text('${(client['ports'] as List? ?? []).length} allowed ports'
                    '${client['last_activity'] == null ? '' : '\nLast activity ${formatMobileDate(client['last_activity'])}'}'),
                  onTap: busy ? null : () => editPermissions(client: client),
                  trailing: PopupMenuButton<String>(
                    enabled: !busy,
                    itemBuilder: (context) => [
                      const PopupMenuItem(value: 'edit', child: Text('Edit')),
                      const PopupMenuItem(value: 'rotate', child: Text('Rotate secret')),
                      PopupMenuItem(value: 'revoke', child: Text('Revoke', style: TextStyle(color: Theme.of(context).colorScheme.error))),
                    ],
                    onSelected: (action) async {
                      if (action == 'edit') {
                        await editPermissions(client: client);
                      } else {
                        pick(client);
                        await change(action);
                      }
                    },
                  ),
                )),
            ] else ...[
              const SizedBox(height: 12),
              for (final p in widget.ports)
                Card(child: ListTile(
                  title: Text('${p['service_name'] ?? ''} · TCP ${p['port']}'),
                  subtitle: Text('${clients.where((item) => (item['ports'] as List).contains(p['port_id'])).length} allowed clients'),
                  onTap: busy ? null : () => editPermissions(portID: p['port_id'] as String),
                  trailing: PopupMenuButton<String>(
                    enabled: !busy,
                    itemBuilder: (_) => const [PopupMenuItem(value: 'edit', child: Text('Edit clients'))],
                    onSelected: (_) => editPermissions(portID: p['port_id'] as String),
                  ),
                )),
            ],
          ],
        ),
      ),
    ),
  );
}

class CredentialDialog extends StatefulWidget {
  const CredentialDialog(
    this.client,
    this.secret,
    this.ports,
    this.publicOrigin, {
    super.key,
  });
  final Json client;
  final String secret;
  final List<Json> ports;
  final String publicOrigin;
  @override
  State<CredentialDialog> createState() => _CredentialDialogState();
}

class _CredentialDialogState extends State<CredentialDialog> {
  String? port;
  String mode = 'all';
  String? failure;

  Future<void> share(String config) async {
    try {
      if (await native.invokeMethod<bool>('shareCurlFile', {'text': config}) != true) {
        throw StateError('Share failed.');
      }
    } catch (e) {
      if (mounted) setState(() => failure = displayError(e));
    }
  }

  Future<void> copy(String value) async {
    try {
      await Clipboard.setData(ClipboardData(text: value));
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Copied')));
    } catch (e) {
      if (mounted) setState(() => failure = displayError(e));
    }
  }

  Widget exportField(String value, {required String label, bool saveFile = false}) {
    return InputDecorator(
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 160),
              child: SingleChildScrollView(
                child: SelectableText(
                  value,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
              ),
            ),
          ),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: 'Copy',
                onPressed: () => copy(value),
                icon: const Icon(Icons.copy, size: 20),
                visualDensity: VisualDensity.compact,
              ),
              if (saveFile)
                IconButton(
                  tooltip: 'Save / share file',
                  onPressed: () => share(value),
                  icon: const Icon(Icons.share, size: 20),
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final options = widget.ports.where(
      (item) => (widget.client['ports'] as List).contains(item['port_id']),
    ).toList();
    final target = port ?? options.firstOrNull?['port_id'];
    final origin = Uri.tryParse(widget.publicOrigin);
    String? urlFor(Object? id) => id != null && origin != null && origin.scheme == 'https' && origin.host.isNotEmpty
        ? origin.replace(path: '/api/v2/automation/grant/$id').toString()
        : null;
    final url = urlFor(target);
    final credential = '${widget.client['id']}:${widget.secret}';
    final credentials = 'digest\nrequest = "POST"\nuser = "$credential"\n';
    String entry(Json p, String u) {
      final service = (p['service_name'] ?? '').toString().replaceAll(RegExp(r'[\r\n\x00-\x1f\x7f]'), ' ').trim();
      final label = service.isEmpty ? 'TCP ${p['port']}' : '$service - TCP ${p['port']}';
      return '\n# $label\nurl = "$u"\n';
    }
    final entries = <String, String>{};
    for (final p in options) {
      final u = urlFor(p['port_id']);
      if (u != null) entries[u] = entry(p, u);
    }
    final content = switch (mode) {
      'all' => entries.isEmpty ? '' : '$credentials${entries.values.join()}',
      'command' => url == null ? '' : 'curl --digest --request POST --user "$credential" "$url"',
      _ => credentials,
    };
    return AlertDialog(
      title: Text('Save secret · ${widget.client['name']}'),
      scrollable: true,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Shown once. Protect exported files like a password.'),
          const SizedBox(height: 12),
          DropdownButton<String>(
            isExpanded: true,
            value: mode,
            items: const [
              DropdownMenuItem(value: 'all', child: Text('All allowed ports')),
              DropdownMenuItem(value: 'credentials', child: Text('Credentials + port URL')),
              DropdownMenuItem(value: 'command', child: Text('curl command (single port)')),
            ],
            onChanged: (value) => setState(() => mode = value ?? 'all'),
          ),
          if (mode != 'all')
            DropdownButton<String>(
              isExpanded: true,
              value: target as String?,
              hint: const Text('Choose port'),
              items: [
                for (final p in options)
                  DropdownMenuItem(value: p['port_id'] as String, child: Text('TCP ${p['port']} · ${p['service_name'] ?? ''}', overflow: TextOverflow.ellipsis)),
              ],
              onChanged: (value) => setState(() => port = value),
            ),
          if (content.isEmpty)
            const Text('Choose an assigned port and configure an HTTPS public API origin.')
          else
            exportField(content, label: mode == 'command' ? 'curl command' : 'curl config', saveFile: mode != 'command'),
          if (mode != 'command' && content.isNotEmpty) ...[
            const SizedBox(height: 12),
            exportField(
              'chmod 600 ~/portkeeper.curl\ncurl --config ~/portkeeper.curl${mode == 'credentials' ? ' "${url ?? 'HTTPS_URL'}"' : ''}',
              label: 'Usage',
            ),
          ],
          if (failure != null) Text(failure!),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
      ],
    );
  }
}

class ManagementPage extends StatefulWidget {
  const ManagementPage(this.api, this.section, {super.key});
  final PortKeeperApi api;
  final String section;
  @override
  State<ManagementPage> createState() => _ManagementPageState();
}

class _ManagementPageState extends State<ManagementPage> {
  bool showRevokedDevices = false;
  List<Json> get visibleDevices => objects(data, 'devices')
      .where((device) => showRevokedDevices || device['revoked'] != true)
      .toList();
  Json data = {};
  String? error;
  bool busy = true;
  bool updating = false;
  bool installingUpdate = false;
  Timer? statusTimer;
  bool polling = false;
  bool get staleCheck {
    if (data['phase'] != 'checking') return false;
    final started = DateTime.tryParse(data['time']?.toString() ?? '');
    return started != null && DateTime.now().difference(started) > const Duration(minutes: 6);
  }
  bool get updateBusy => !staleCheck && {'queued', 'checking', 'installing', 'recovering'}.contains(data['phase']);
  @override
  void dispose() { statusTimer?.cancel(); super.dispose(); }
  Map<String, String> filters = {};

  @override
  void initState() {
    super.initState();
    unawaited(load());
    if (widget.section == 'update') {
      statusTimer = Timer.periodic(const Duration(seconds: 3), (_) async {
        if (!mounted || busy || polling) return;
        polling = true;
        try {
          await load(quiet: true);
        } finally {
          polling = false;
        }
      });
    }
  }

  Future<void> load({String? cursor, bool quiet = false}) async {
    if (!quiet) {
      setState(() {
        busy = true;
        error = null;
      });
    }
    try {
      final query = widget.section == 'audit'
          ? {...filters, 'before': ?cursor}
          : null;
      final result = await widget.api.call(
        'GET',
        widget.section == 'update' ? 'update/status' : widget.section,
        query: query?.isEmpty == true ? null : query,
      );
      if (widget.section == 'update' && !quiet) {
        try {
          final history = await widget.api.call('GET', 'update/history');
          result['history'] = history['entries'];
        } catch (e) {
          result['history'] = data['history'];
          result['history_error'] = displayError(e);
        }
      } else if (widget.section == 'update') {
        result['history'] = data['history'];
        result['history_error'] = data['history_error'];
      }
      if (mounted) {
        setState(() {
          data = result;
          error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted && !quiet) setState(() => busy = false);
    }
  }

  Future<void> filter() async {
    const fields = {
      'port': 'TCP port',
      'actor': 'Client or actor ID',
      'method': 'Method',
      'result': 'Result',
    };
    final values = await ask(context, 'Filter audit', [
      for (final field in fields.entries)
        Input(field.value, value: filters[field.key] ?? ''),
    ]);
    if (values == null || !mounted) return;
    var index = 0;
    filters = {for (final key in fields.keys) key: values[index++].trim()}
      ..removeWhere((_, value) => value.isEmpty);
    await load();
  }

  Future<void> renameDevice(Json device) async {
    final values = await ask(context, 'Rename device', [
      Input('Device name', value: device['name'] as String),
    ], server: widget.api.profile.label);
    if (values == null || !mounted) return;
    final name = values.first.trim();
    if (name.isEmpty || name.runes.length > 80) {
      setState(() => error = 'Enter a device name of 1–80 characters.');
      return;
    }
    setState(() { busy = true; error = null; });
    try {
      await widget.api.call('PUT', 'devices/${device['id']}', body: {'name': name});
      if (mounted) await load();
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> revoke(Json device) async {
    if (!await confirm(
          context,
          'Revoke device?',
          'The device loses signed API access immediately.',
        ) ||
        !mounted) {
      return;
    }
    setState(() => busy = true);
    try {
      await widget.api.call('DELETE', 'devices/${device['id']}');
      if (mounted) await load();
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> update(bool apply) async {
    bool? verify;
    if (apply) {
      try {
        final policy = await widget.api.call('GET', 'update/policy');
        if (!mounted) return;
        var selected = policy['verify_signature'] == true;
        final accepted = await showDialog<bool>(context: context, builder: (context) => StatefulBuilder(builder: (context, change) => AlertDialog(
          title: const Text('Install update?'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            CheckboxListTile(title: const Text('Verify release signature'), value: selected, onChanged: (v) => change(() => selected = v ?? false)),
            if (!selected) const Text('Signature verification is disabled for this update only. HTTPS and SHA-256 remain enabled.'),
          ]),
          actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Install'))],
        )));
        if (accepted != true || !mounted) return;
        verify = selected;
      } catch (e) {
        if (e is PortKeeperError &&
            ((e.status == 404 && e.code == 'unknown_endpoint') ||
             (e.status == 503 && e.code == 'release_policy_unavailable'))) {
          if (!mounted) return;
          final accepted = await confirm(context, 'Update with server policy?', 'Release policy information is unavailable. Continue using the existing server verification policy without changing it?');
          if (!accepted || !mounted) return;
        } else {
          if (mounted) setState(() => error = displayError(e));
          return;
        }
      }
    }
    if (!mounted) return;
    setState(() {
      busy = true;
      updating = true;
      installingUpdate = apply;
      error = null;
    });
    try {
      try {
        await widget.api.call('POST', apply ? 'update/start' : 'update/check', body: apply && verify != null ? {'verify_signature': verify} : null);
      } catch (e) {
        if (!apply ||
            (e is! SocketException &&
                e is! HttpException &&
                e is! TimeoutException)) {
          rethrow;
        }
      }
      final terminal = apply
          ? {'succeeded', 'failed', 'rolled_back', 'current'}
          : {'available', 'current', 'failed'};
      for (var i = 0; i < 45 && mounted; i++) {
        await Future<void>.delayed(const Duration(seconds: 3));
        if (!mounted) break;
        await load(quiet: true);
        if (error == null && terminal.contains(data['phase'])) {
          await load();
          return;
        }
      }
      if (mounted && error == null) {
        setState(
          () => error = 'Timed out waiting for the server. The updater may still be running; refresh to check its status.',
        );
      }
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted) {
        setState(() {
          updating = false;
          installingUpdate = false;
          busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: serverTitle(context,
        {
          'update': 'Server update',
          'devices': 'Administrator devices',
          'audit': 'Grant audit',
        }[widget.section]!, widget.api.profile.label,
      ),
    ),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (busy && widget.section != 'update') const LinearProgressIndicator(),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (widget.section == 'update' && data['history_error'] != null)
            Text('Update history unavailable: ${data['history_error']}'),
          if (widget.section != 'update') OutlinedButton(
            onPressed: busy ? null : () => load(),
            child: const Text('Refresh'),
          ),
          if (widget.section == 'devices') ...[
            CheckboxListTile(
              title: const Text('Show revoked devices'),
              value: showRevokedDevices,
              onChanged: (value) => setState(() => showRevokedDevices = value ?? false),
              controlAffinity: ListTileControlAffinity.leading,
              contentPadding: EdgeInsets.zero,
            ),
            if (!busy && error == null && visibleDevices.isEmpty)
              Text(showRevokedDevices ? 'No enrolled devices.' : 'No active devices.'),
            for (final device in visibleDevices)
              ListTile(
                title: Text(device['name'] as String),
                subtitle: Text('${device['id']}\n${formatMobileDate(device['created_at'])}'),
                trailing: device['revoked'] == true
                    ? const Text('Revoked')
                    : PopupMenuButton<String>(
                        enabled: !busy,
                        itemBuilder: (context) => [
                          const PopupMenuItem(value: 'rename', child: Text('Rename')),
                          PopupMenuItem(value: 'revoke', child: Text('Revoke', style: TextStyle(color: Theme.of(context).colorScheme.error))),
                        ],
                        onSelected: (action) async {
                          if (action == 'rename') {
                            await renameDevice(device);
                          } else if (action == 'revoke') {
                            await revoke(device);
                          }
                        },
                      ),
              ),
          ],
          if (widget.section == 'audit') ...[
            OutlinedButton(
              onPressed: busy ? null : filter,
              child: const Text('Filter audit'),
            ),
            for (final event in objects(data, 'events'))
              ListTile(
                title: Text(
                  '${event['method']} · ${event['result']} · TCP ${event['port'] ?? '—'}',
                ),
                subtitle: Text(
                  '${formatMobileDate(event['time'])}\n${event['actor_name'] ?? event['actor'] ?? 'Unknown client'}${event['verified'] == true ? '' : ' (unverified)'}${(event['client_info'] as String? ?? '').isEmpty ? '' : '\n${event['client_info']}'}\n${event['source_ip'] == event['target_ip'] || event['target_ip'] == null ? 'IP: ${event['source_ip'] ?? '—'}' : 'Source IP: ${event['source_ip'] ?? '—'}\nTarget IP: ${event['target_ip']}'}${(event['reason'] as String? ?? '').isEmpty ? '' : '\n${event['reason']}'}',
                ),
              ),
            if ((data['next_before'] as String? ?? '').isNotEmpty)
              OutlinedButton(
                onPressed: busy
                    ? null
                    : () => load(cursor: data['next_before'] as String),
                child: const Text('Older events'),
              ),
          ],
          if (widget.section == 'update') ...[
            Text(
              'Installed ${data['installed'] ?? 'unknown'}\nAvailable ${data['available'] ?? 'unknown'}',
            ),
            if (data['last_checked'] != null)
              Text('Last checked: ${formatMobileDate(data['last_checked'])}'),
            if (data['phase'] == 'failed' || data['phase'] == 'rolled_back')
              Text(data['message'] as String? ?? 'Update failed', style: TextStyle(color: Theme.of(context).colorScheme.error)),
            if (staleCheck) const Text('The server check has exceeded its time limit. Retry the check.'),
            OutlinedButton(
              onPressed: busy || updateBusy ? null : () => update(false),
              child: (updating && !installingUpdate) || (!updating && updateBusy && {'queued', 'checking'}.contains(data['phase']))
                  ? const Row(mainAxisSize: MainAxisSize.min, children: [SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)), SizedBox(width: 8), Text('Checking for updates…')])
                  : const Text('Check for update'),
            ),
            FilledButton(
              onPressed: busy || updateBusy || !{'available', 'failed'}.contains(data['phase'])
                  ? null
                  : () => update(true),
              child: (updating && installingUpdate) || {'installing', 'recovering'}.contains(data['phase'])
                  ? Row(mainAxisSize: MainAxisSize.min, children: [const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)), const SizedBox(width: 8), Text(data['phase'] == 'recovering' ? 'Restoring previous version…' : 'Installing update…')])
                  : const Text('Install update'),
            ),
            const Text('Installed updates (last 10)'),
            for (final entry in objects(data, 'history').reversed.where((e) => e['phase'] == 'succeeded').take(10))
              ListTile(
                title: Text('${entry['installed']}'),
                subtitle: Text(
                  formatMobileDate(entry['time']),
                ),
              ),
          ],
        ],
      ),
    ),
  );
}

class LegacyLinksPage extends StatefulWidget {
  const LegacyLinksPage(this.api, this.id, this.port, {super.key});
  final PortKeeperApi api;
  final String id;
  final int port;
  @override
  State<LegacyLinksPage> createState() => _LegacyLinksPageState();
}

class _LegacyLinksPageState extends State<LegacyLinksPage> {
  Json data = {};
  bool busy = false;
  String? error;
  final visible = <int>{};
  List<Json> get aliases => objects(data, 'rules').where((r) => r['port_id'] == widget.id).toList();
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final next = await widget.api.call('GET', 'ports');
      if (mounted) setState(() { data = next; error = null; });
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    }
  }

  Future<void> change(int index, {bool? enabled, bool rotate = false}) async {
    if (busy) return;
    final current = aliases;
    if (rotate && !await confirm(context, 'Rotate GUID?', 'The old URL will stop working. Existing temporary grants remain valid until expiry.')) return;
    if (!mounted) return;
    setState(() { busy = true; error = null; });
    try {
      await widget.api.call(rotate ? 'POST' : 'PUT', 'ports/${widget.id}${rotate ? '/rotate' : ''}', body: {
        'revision': data['revision'],
        'rules': rotate ? [{'guid': current[index]['guid']}] : [
          for (var i = 0; i < current.length; i++)
            {...current[i], if (i == index) 'legacy_enabled': enabled},
        ],
      });
      await load();
    } catch (e) {
      if (mounted) setState(() => error = displayError(e));
    } finally {
      if (mounted) {
        setState(() => busy = false);
      }
    }
  }

  Future<void> copy(String guid) async {
    final origin = Uri.tryParse(data['public_base_url'] as String? ?? '');
    if (origin == null || !origin.hasAuthority || !['http', 'https'].contains(origin.scheme)) {
      setState(() => error = 'Set a public API URL in Settings.');
      return;
    }
    if (origin.scheme == 'http' && !await confirm(context, 'Copy a plaintext link?', 'HTTP exposes this Legacy credential in transit.')) return;
    if (!mounted) return;
    final url = origin.replace(pathSegments: [guid], query: 'client_id=').toString();
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('URL copied:\n$url'), duration: const Duration(seconds: 5)),
      );
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text('Legacy Links · TCP ${widget.port}')),
    body: RefreshIndicator(
      onRefresh: load,
      child: ListView(physics: const AlwaysScrollableScrollPhysics(), padding: const EdgeInsets.all(16), children: [
        const Text('Disabled links cannot open access. Existing temporary grants remain valid until expiry. Changes are saved immediately.'),
        if (busy) const LinearProgressIndicator(),
        if (error != null) Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        for (var i = 0; i < aliases.length; i++)
          Builder(builder: (context) {
            final rule = aliases[i];
            final guid = rule['guid'] as String? ?? '';
            final enabled = guid.isNotEmpty && rule['legacy_enabled'] != false;
            return Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SwitchListTile(contentPadding: EdgeInsets.zero, title: Text(rule['service_name'] as String? ?? 'Legacy link'), value: enabled, onChanged: busy ? null : (value) => change(i, enabled: value)),
              Row(children: [
                Expanded(child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(guid.isEmpty ? 'Not generated' : visible.contains(i) ? guid : '••••••••••••••••', maxLines: 1, softWrap: false, style: const TextStyle(fontFamily: 'monospace', fontSize: 14)),
                )),
                IconButton(tooltip: visible.contains(i) ? 'Hide GUID' : 'Show GUID', onPressed: guid.isEmpty ? null : () => setState(() { if (!visible.add(i)) { visible.remove(i); } }), icon: Icon(visible.contains(i) ? Icons.visibility_off : Icons.visibility)),
                IconButton(tooltip: 'Copy GUID', onPressed: guid.isEmpty ? null : () async {
                  await Clipboard.setData(ClipboardData(text: guid));
                  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('GUID copied')));
                }, icon: const Icon(Icons.copy), iconSize: 20),
              ]),
              Wrap(spacing: 8, children: [
                OutlinedButton.icon(onPressed: busy || guid.isEmpty ? null : () => copy(guid), icon: const Icon(Icons.copy), label: const Text('Copy URL')),
                OutlinedButton.icon(onPressed: busy || guid.isEmpty ? null : () => change(i, rotate: true), icon: const Icon(Icons.refresh), label: const Text('Rotate GUID')),
              ]),
            ])));
          }),
      ]),
    ),
  );
}


class PortKeeperLogoPainter extends CustomPainter {
  const PortKeeperLogoPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 64, size.height / 64);
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(0, 0, 64, 64), const Radius.circular(14)),
      Paint()..color = const Color(0xff0b1220),
    );
    final shield = Path()
      ..moveTo(32, 7)..lineTo(52, 15)..lineTo(52, 31)
      ..cubicTo(52, 45, 43.4, 53, 32, 58)
      ..cubicTo(20.6, 53, 12, 45, 12, 31)
      ..lineTo(12, 15)..close();
    canvas.drawPath(shield, Paint()..shader = const LinearGradient(
      begin: Alignment.topLeft, end: Alignment.bottomRight,
      colors: [Color(0xff60a5fa), Color(0xff2563eb)],
    ).createShader(const Rect.fromLTWH(12, 7, 40, 51)));
    final inner = Path()
      ..moveTo(32, 14)..lineTo(45, 19)..lineTo(45, 31)
      ..cubicTo(45, 40.8, 40, 46.7, 32, 50.9)
      ..cubicTo(24, 46.7, 19, 40.8, 19, 31)
      ..lineTo(19, 19)..close();
    canvas.drawPath(inner, Paint()..color = const Color(0xb810233d));
    final keyhole = Paint()..color = const Color(0xfff8fafc);
    canvas.drawCircle(const Offset(32, 29), 6.5, keyhole);
    canvas.drawPath(Path()..moveTo(30, 32)..lineTo(34, 32)
      ..lineTo(37.1, 44)..lineTo(26.9, 44)..close(), keyhole);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant PortKeeperLogoPainter oldDelegate) => false;
}

class MobileUpdateIcon extends StatelessWidget {
  const MobileUpdateIcon({super.key, required this.icon, required this.available});
  final IconData icon;
  final bool available;

  @override
  Widget build(BuildContext context) => Stack(
    clipBehavior: Clip.none,
    children: [
      Icon(icon),
      if (available)
        Positioned(
          right: -5,
          top: -5,
          child: Semantics(
            label: 'Update available',
            child: const CircleAvatar(
              radius: 8,
              backgroundColor: Color(0xffd32f2f),
              child: Icon(Icons.arrow_upward, size: 12, color: Color(0xffffffff)),
            ),
          ),
        ),
    ],
  );
}

class MobileUpdateCheck extends ChangeNotifier {
  late final version = native.invokeMethod<String>('appVersion');
  bool checking = false;
  bool _disposed = false;
  bool installing = false;
  String? availableVersion;
  String? installStatus;
  double? downloadProgress;
  @override
  void dispose() { _disposed = true; super.dispose(); }
  String? updateStatus;
  bool _cacheLoaded = false;
  String? _availableAsset;

  Future<List<String>> _assetNames(String version) async {
    final abis = await native.invokeListMethod<String>('mobileAbis') ?? <String>[];
    const suffixes = {'arm64-v8a': 'arm64', 'armeabi-v7a': 'armv7', 'x86_64': 'x86_64'};
    return [
      for (final abi in abis)
        if (suffixes.containsKey(abi)) 'portkeeper-android-$version-${suffixes[abi]}.apk',
      'portkeeper-android-$version.apk',
    ];
  }

  Future<void> checkUpdates() async {
    if (_disposed || checking || installing) return;
    checking = true;
    notifyListeners();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final installed = await version;
      if (installed == null) throw StateError('Installed version unavailable');
      final pattern = RegExp(r'^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$');
      List<BigInt> parts(String value) {
        if (!pattern.hasMatch(value)) throw FormatException('Invalid version', value);
        return value.split('.').map(BigInt.parse).toList();
      }
      int compare(String a, String b) {
        final x = parts(a), y = parts(b);
        for (var i = 0; i < 3; i++) {
          final c = x[i].compareTo(y[i]);
          if (c != 0) return c;
        }
        return 0;
      }
      parts(installed);
      if (!_cacheLoaded) {
        _cacheLoaded = true;
        try {
          final cached = await native.invokeMethod<String>('loadMobileAvailableVersion');
          if (!_disposed && cached != null && pattern.hasMatch(cached) && compare(cached, installed) > 0) {
            availableVersion = cached;
            updateStatus = 'Update available: $cached';
            notifyListeners();
          }
        } catch (_) { /* Discovery can proceed without cached data. */ }
      }
      String? latest;
      String? latestAsset;
      for (var page = 1; ; page++) {
        final uri = Uri.https('api.github.com', '/repos/ttanga/PortKeeper/releases', {'per_page': '100', 'page': page.toString()});
        final request = await client.getUrl(uri).timeout(const Duration(seconds: 15));
        request.headers.set('User-Agent', 'PortKeeper-Mobile');
        request.headers.set('Accept', 'application/vnd.github+json');
        final response = await request.close().timeout(const Duration(seconds: 15));
        if (response.statusCode != 200) throw HttpException('GitHub HTTP ${response.statusCode}');
        final releases = jsonDecode(await utf8.decoder.bind(response).join().timeout(const Duration(seconds: 30))) as List<dynamic>;
        for (final release in releases) {
          if (release is! Map || release['draft'] != false || release['prerelease'] != false) continue;
          final tag = release['tag_name'];
          if (tag is! String || !tag.startsWith('mobile-v')) continue;
          final candidate = tag.substring(8);
          if (!pattern.hasMatch(candidate)) continue;
          final assets = release['assets'];
          if (assets is! List || !assets.any((a) => a is Map && a['name'] == 'mobile-checksums.txt')) continue;
          final names = await _assetNames(candidate);
          final compatible = names.where((name) => assets.any((a) => a is Map && a['name'] == name));
          if (compatible.isEmpty) continue;
          if (latest == null || compare(candidate, latest) > 0) {
            latest = candidate;
            latestAsset = compatible.first;
          }
        }
        if (releases.length < 100) break;
        if (page >= 100) throw StateError('Too many release pages');
      }
      final found = latest;
      if (!_disposed) {
        availableVersion = found != null && compare(found, installed) > 0 ? found : null;
        _availableAsset = availableVersion == null ? null : latestAsset;
        try {
          await native.invokeMethod<bool>('saveMobileAvailableVersion', {'version': availableVersion});
        } catch (_) { /* Keep the current discovery result in memory. */ }
      }
      if (!_disposed) updateStatus = found == null ? 'No mobile releases published' : compare(found, installed) > 0 ? 'Update available: $found' : 'You are up to date';
    } catch (e) {
      if (!_disposed) updateStatus = 'Check failed: ${displayError(e)}';
    } finally {
      client.close(force: true);
      checking = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> installUpdate() async {
    if (_disposed || checking || installing) return;
    if (_availableAsset == null) await checkUpdates();
    final target = availableVersion;
    final name = _availableAsset;
    if (_disposed || checking || installing || target == null || name == null) return;
    installing = true;
    installStatus = 'Downloading update…';
    downloadProgress = null;
    notifyListeners();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    File? apk;
    bool handedOff = false;
    try {
      final permission = await native.invokeMethod<bool>('allowMobileInstall');
      if (permission != true) {
        installStatus = 'Allow installation from this app in Android settings, then tap Install again.';
        return;
      }
      final base = 'https://github.com/ttanga/PortKeeper/releases/download/mobile-v$target/';
      Future<HttpClientResponse> get(String url) async {
        final request = await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 20));
        request.headers.set('User-Agent', 'PortKeeper-Mobile');
        final response = await request.close().timeout(const Duration(seconds: 30));
        if (response.statusCode != 200) throw HttpException('Download HTTP ${response.statusCode}');
        return response;
      }
      final checksums = await get('${base}mobile-checksums.txt');
      final checksumBytes = <int>[];
      await for (final List<int> chunk in checksums.timeout(const Duration(seconds: 30))) {
        checksumBytes.addAll(chunk);
        if (checksumBytes.length > 65536) throw const FormatException('Checksum file too large');
      }
      String? expected;
      for (final line in utf8.decode(checksumBytes).split('\n')) {
        final match = RegExp(r'^([a-fA-F0-9]{64}) [ *](.+)$').firstMatch(line.trimRight());
        if (match != null && match.group(2) == name) expected = match.group(1)!.toLowerCase();
      }
      if (expected == null) throw const FormatException('APK checksum missing');
      final path = await native.invokeMethod<String>('mobileUpdatePath');
      if (path == null) throw StateError('Update storage unavailable');
      apk = File(path);
      final response = await get(base + name);
      final int total = response.contentLength;
      var received = 0;
      final sink = apk.openWrite();
      try {
        await for (final List<int> chunk in response.timeout(const Duration(seconds: 30))) {
          received += chunk.length;
          if (received > 256 * 1024 * 1024) throw const FormatException('APK too large');
          sink.add(chunk);
          if (total > 0) downloadProgress = (received / total).clamp(0.0, 1.0).toDouble();
          if (!_disposed) notifyListeners();
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      installStatus = 'Verifying update…';
      downloadProgress = null;
      if (!_disposed) notifyListeners();
      final digest = await sha256.bind(apk.openRead()).first;
      if (digest.toString() != expected) throw const FormatException('APK checksum mismatch');
      if (_disposed) return;
      handedOff = await native.invokeMethod<bool>('installMobileUpdate', {'version': target}) == true;
      if (!handedOff) throw StateError('Android installer unavailable');
      installStatus = 'Confirm installation in Android.';
    } catch (e) {
      installStatus = 'Installation failed: ${displayError(e)}';
    } finally {
      client.close(force: true);
      if (!handedOff && apk != null) {
        try { await apk.delete(); } catch (_) {}
      }
      installing = false;
      if (!_disposed) notifyListeners();
    }
  }

}

class AppSettings extends StatefulWidget {
  const AppSettings({super.key, required this.dark, this.updates});
  final ValueNotifier<bool>? dark;
  final MobileUpdateCheck? updates;
  @override
  State<AppSettings> createState() => _AppSettingsState();
}

class _AppSettingsState extends State<AppSettings> {
  late final updates = widget.updates ?? MobileUpdateCheck();
  @override
  void dispose() {
    if (widget.updates == null) updates.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Settings')),
    body: ListView(children: [
      if (widget.dark != null)
        ValueListenableBuilder<bool>(
          valueListenable: widget.dark!,
          builder: (context, enabled, _) => SwitchListTile(
            title: const Text('Dark theme'),
            value: enabled,
            onChanged: (value) async {
              try {
                final saved = await native.invokeMethod<bool>('saveDarkTheme', {'enabled': value});
                if (saved != true) throw StateError('Could not save theme.');
                widget.dark!.value = value;
              } catch (e) {
                if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(displayError(e))));
              }
            },
          ),
        ),
      const Divider(),
      FutureBuilder<String?>(
        future: updates.version,
        builder: (context, snapshot) => ListTile(
          leading: const Icon(Icons.info_outline),
          title: const Text('App version'),
          subtitle: Text(snapshot.hasError
              ? 'Unavailable'
              : snapshot.connectionState == ConnectionState.done
                  ? snapshot.data ?? 'Unavailable'
                  : 'Loading…'),
        ),
      ),
      AnimatedBuilder(
        animation: updates,
        builder: (context, _) => ListTile(
          leading: MobileUpdateIcon(icon: Icons.refresh, available: updates.availableVersion != null),
          title: Text(updates.checking ? 'Checking for updates…' : 'Check for updates'),
          subtitle: updates.updateStatus == null ? null : Text(updates.updateStatus!),
          trailing: updates.checking ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2)) : null,
          enabled: !updates.checking && !updates.installing,
          onTap: updates.checking || updates.installing ? null : updates.checkUpdates,
        ),
      ),
      AnimatedBuilder(
        animation: updates,
        builder: (context, _) => Column(children: [
          if (updates.availableVersion != null)
            FilledButton.icon(
              onPressed: updates.checking || updates.installing ? null : updates.installUpdate,
              icon: const Icon(Icons.download),
              label: Text('Install ${updates.availableVersion!}'),
            ),
          if (updates.installing) LinearProgressIndicator(value: updates.downloadProgress),
          if (updates.installStatus != null) Padding(padding: const EdgeInsets.all(12), child: Text(updates.installStatus!)),
        ]),
      ),
    ]),
  );
}
