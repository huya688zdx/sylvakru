import 'package:material_ui/material_ui.dart';
import 'package:smooth_corner/smooth_corner.dart';
import 'package:sylvakru/base/services/color_manager.dart';
import 'package:sylvakru/base/services/usb_audio_service.dart';
import 'package:sylvakru/l10n/generated/app_localizations.dart';

class UsbAudioEventListener extends StatefulWidget {
  final Widget child;

  const UsbAudioEventListener({super.key, required this.child});

  @override
  State<UsbAudioEventListener> createState() => _UsbAudioEventListenerState();
}

class _UsbAudioEventListenerState extends State<UsbAudioEventListener> {
  UsbAudioDeviceEvent? _lastEvent;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _disconnectMessage;

  @override
  void initState() {
    super.initState();
    usbAudioEventNotifier.addListener(_handleUsbAudioEvent);
  }

  @override
  void dispose() {
    usbAudioEventNotifier.removeListener(_handleUsbAudioEvent);
    super.dispose();
  }

  void _handleUsbAudioEvent() {
    final event = usbAudioEventNotifier.value;
    if (event == null || identical(event, _lastEvent)) {
      return;
    }
    _lastEvent = event;

    _disconnectMessage?.close();
    _disconnectMessage = null;
    if (event.type == UsbAudioDeviceEventType.removed) _showRemovedMessage();
  }

  void _showRemovedMessage() {
    final background = Color.alphaBlend(
      colorManager.getSpecificMenuColor(),
      colorManager.getSpecificBgBaseColor(),
    );
    final message = ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
        backgroundColor: background,
        shape: SmoothRectangleBorder(
          smoothness: 1,
          borderRadius: BorderRadius.circular(14),
        ),
        content: Row(
          children: [
            Icon(
              Icons.usb_off_rounded,
              color: colorManager.getSpecificIconColor(),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                AppLocalizations.of(context).usbDacDisconnected,
                style: TextStyle(color: colorManager.getSpecificTextColor()),
              ),
            ),
          ],
        ),
      ),
    );
    _disconnectMessage = message;
    message?.closed.then((_) {
      if (identical(_disconnectMessage, message)) _disconnectMessage = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
