import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chrome.dart';
import 'localization.dart';

String brightonDiskSize(BuildContext context, int bytes) =>
    context.strings.diskCapacity((bytes * 100 / (1 << 30)).round() / 100);

class BrightonProfiles extends StatefulWidget {
  const BrightonProfiles({
    super.key,
    required this.commands,
    required this.firmwares,
    required this.guest,
    required this.capacity,
    required this.capacities,
    required this.events,
    required this.initialStatus,
    required this.onDocument,
    required this.onApps,
  });

  final MethodChannel commands;
  final List<Map<Object?, Object?>> firmwares;
  final int guest;
  final int capacity;
  final List<int> capacities;
  final Stream<dynamic> events;
  final Map<String, Object?> initialStatus;
  final ValueChanged<String> onDocument;
  final VoidCallback onApps;

  @override
  State<BrightonProfiles> createState() => _BrightonProfilesState();
}

class _BrightonProfilesState extends State<BrightonProfiles> {
  late var _profiles = _load();
  bool _saving = false;

  Future<List<Map<Object?, Object?>>> _load() async =>
      await widget.commands.invokeListMethod<Map<Object?, Object?>>(
        'deviceProfiles',
      ) ??
      [];

  void _reload() {
    final request = _load();
    setState(() {
      _profiles = request;
    });
  }

  Future<void> _save(String command, Object arguments) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await widget.commands.invokeMethod<void>(command, arguments);
      if (mounted) _reload();
    } on PlatformException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error.message ?? context.strings.operationError),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _edit({String? id, String initialName = ''}) async {
    final creating = id == null;
    final form = GlobalKey<FormState>();
    var name = initialName;
    var guest = widget.guest.clamp(0, widget.firmwares.length - 1);
    var capacity = widget.capacities.contains(widget.capacity)
        ? widget.capacity
        : widget.capacities.first;
    final values = await showBrightonDialog<Map<String, Object>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          scrollable: true,
          title: Text(
            creating
                ? context.strings.newProfile
                : context.strings.renameProfile,
          ),
          content: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextFormField(
                  initialValue: initialName,
                  decoration: InputDecoration(
                    labelText: context.strings.profileName,
                  ),
                  textCapitalization: TextCapitalization.sentences,
                  maxLength: 80,
                  onChanged: (value) => name = value,
                  validator: (value) => value == null || value.trim().isEmpty
                      ? context.strings.profileNameRequired
                      : null,
                ),
                if (creating) ...[
                  const SizedBox(height: 8),
                  DropdownButton<int>(
                    borderRadius: BorderRadius.circular(20),
                    dropdownColor: Theme.of(
                      context,
                    ).colorScheme.surfaceContainerHigh,
                    value: guest,
                    isExpanded: true,
                    items: [
                      for (final (index, firmware) in widget.firmwares.indexed)
                        DropdownMenuItem(
                          value: index,
                          child: Text(firmware['label'] as String),
                        ),
                    ],
                    onChanged: (value) => update(() => guest = value!),
                  ),
                  DropdownButton<int>(
                    borderRadius: BorderRadius.circular(20),
                    dropdownColor: Theme.of(
                      context,
                    ).colorScheme.surfaceContainerHigh,
                    value: capacity,
                    isExpanded: true,
                    items: [
                      for (final size in widget.capacities)
                        DropdownMenuItem(
                          value: size,
                          child: Text(context.strings.gibibytes(size)),
                        ),
                    ],
                    onChanged: (value) => update(() => capacity = value!),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.strings.cancel),
            ),
            FilledButton(
              onPressed: () {
                if (form.currentState!.validate()) {
                  Navigator.pop(context, {
                    'name': name.trim(),
                    if (creating) ...{'guest': guest, 'capacity': capacity},
                    if (id != null) 'id': id,
                  });
                }
              },
              child: Text(context.strings.save),
            ),
          ],
        ),
      ),
    );
    if (mounted && values != null) {
      await _save(creating ? 'createProfile' : 'renameProfile', values);
    }
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<dynamic>(
    stream: widget.events,
    builder: (context, snapshot) => _build(
      context,
      snapshot.data as Map<Object?, Object?>? ?? widget.initialStatus,
    ),
  );

  Widget _build(BuildContext context, Map<Object?, Object?> status) {
    final idle = status['busy'] == false && status['hasSession'] == false;
    final canEdit = idle && !_saving;
    final canInstall =
        !_saving &&
        status['busy'] == false &&
        (idle || status['terminal'] == true);
    final inset = ((MediaQuery.sizeOf(context).width - 640) / 2).clamp(
      16.0,
      double.infinity,
    );
    final bottom = MediaQuery.viewPaddingOf(context).bottom;
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: brightonAppBar(
        context,
        Text(context.strings.deviceProfiles),
        actions: [
          IconButton(
            onPressed: canEdit && widget.firmwares.isNotEmpty ? _edit : null,
            icon: const Icon(Icons.add_rounded),
            tooltip: context.strings.newProfile,
          ),
        ],
      ),
      body: FutureBuilder(
        future: _profiles,
        builder: (context, snapshot) {
          final profiles = snapshot.data;
          if (snapshot.hasError) {
            return Center(
              child: FilledButton.tonalIcon(
                onPressed: _reload,
                icon: const Icon(Icons.refresh_rounded),
                label: Text(context.strings.retry),
              ),
            );
          }
          if (profiles == null) {
            return Center(
              child: BrightonLoading(label: context.strings.loadingSettings),
            );
          }
          return Scrollbar(
            child: ListView.separated(
              primary: true,
              padding: EdgeInsets.fromLTRB(
                inset,
                12,
                inset,
                bottom > 16 ? bottom : 16,
              ),
              itemCount: profiles.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (context, index) {
                final profile = profiles[index];
                final id = profile['id'] as String;
                final name = profile['name'] as String;
                final selected = profile['selected'] == true;
                final size = brightonDiskSize(context, profile['bytes'] as int);
                return Card(
                  margin: EdgeInsets.zero,
                  color: selected
                      ? colors.secondaryContainer
                      : colors.surfaceContainerHigh,
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ListTile(
                        leading: Icon(
                          selected
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked,
                          color: selected
                              ? colors.primary
                              : colors.onSurfaceVariant,
                        ),
                        selected: selected,
                        title: Text(
                          name.isEmpty ? context.strings.defaultProfile : name,
                        ),
                        subtitle: Text("${profile['release']} · $size"),
                        onTap: canEdit && !selected
                            ? () => _save('selectProfile', id)
                            : null,
                        trailing: IconButton(
                          tooltip: context.strings.renameProfile,
                          onPressed: canEdit
                              ? () => _edit(id: id, initialName: name)
                              : null,
                          icon: const Icon(Icons.edit_outlined),
                        ),
                      ),
                      if (selected && profile['ready'] == true)
                        ExpansionTile(
                          key: PageStorageKey(id),
                          leading: const Icon(Icons.apps_rounded),
                          title: Text(context.strings.appsAndFiles),
                          children: [
                            for (final (kind, label, icon) in [
                              (
                                'ipa',
                                context.strings.installIpa,
                                Icons.apps_rounded,
                              ),
                              (
                                'deb',
                                context.strings.addDeb,
                                Icons.inventory_2_outlined,
                              ),
                              (
                                'photo',
                                context.strings.addPhotos,
                                Icons.photo_outlined,
                              ),
                              (
                                'file',
                                context.strings.addFiles,
                                Icons.attach_file_rounded,
                              ),
                            ])
                              ListTile(
                                leading: Icon(icon),
                                title: Text(label),
                                onTap:
                                    ((kind == 'ipa' || kind == 'deb')
                                        ? canInstall
                                        : canEdit)
                                    ? () => widget.onDocument(kind)
                                    : null,
                              ),
                            ListTile(
                              leading: const Icon(Icons.list_alt_outlined),
                              title: Text(context.strings.installedApps),
                              onTap: canInstall ? widget.onApps : null,
                            ),
                          ],
                        ),
                    ],
                  ),
                );
              },
            ),
          );
        },
      ),
    );
  }
}
