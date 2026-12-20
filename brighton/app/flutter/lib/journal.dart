import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chrome.dart';
import 'localization.dart';

Future<void> copyBrightonText(
  BuildContext context,
  String text, {
  required String confirmation,
}) async {
  final failure = context.strings.clipboardError;
  var message = confirmation;
  try {
    await Clipboard.setData(ClipboardData(text: text));
  } on PlatformException {
    message = failure;
  }
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

class BrightonJournal extends StatelessWidget {
  const BrightonJournal({
    super.key,
    this.log,
    this.loading = false,
    this.error = false,
    this.onRefresh,
  });

  final String? log;
  final bool loading;
  final bool error;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final content = log;
    final hasLog =
        content != null &&
        content.trim().isNotEmpty &&
        content.trim() != 'null';
    final safe = MediaQuery.viewPaddingOf(context);
    return Scaffold(
      appBar: brightonAppBar(
        context,
        Text(strings.journal),
        actions: [
          IconButton(
            tooltip: strings.copyLogs,
            onPressed: !loading && !error && hasLog
                ? () => copyBrightonText(
                    context,
                    content,
                    confirmation: strings.logsCopied,
                  )
                : null,
            icon: const Icon(Icons.copy_rounded),
          ),
          if (onRefresh != null)
            IconButton(
              tooltip: strings.refreshJournal,
              onPressed: loading ? null : onRefresh,
              icon: const Icon(Icons.refresh_rounded),
            ),
        ],
      ),
      body: BrightonBackdrop(
        child: loading
            ? Center(child: BrightonLoading(label: strings.refreshJournal))
            : ScrollConfiguration(
                behavior: ScrollConfiguration.of(
                  context,
                ).copyWith(scrollbars: false),
                child: Scrollbar(
                  child: SingleChildScrollView(
                    primary: true,
                    padding: EdgeInsets.fromLTRB(
                      safe.left + 16,
                      16,
                      safe.right + 16,
                      safe.bottom > 16 ? safe.bottom : 16,
                    ),
                    child: SelectableText(
                      error
                          ? strings.journalReadError
                          : hasLog
                          ? content
                          : strings.journalEmpty,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
