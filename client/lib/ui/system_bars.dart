// Android draws the app edge to edge, under the status bar and the
// navigation bar (Android 15 and later always do). Most pages have an app
// bar that keeps clear of the status bar, but nothing kept the bottom of a
// page, a sheet or a dialog clear of the navigation bar, nor a page without
// an app bar clear of the status bar. The app keeps out of the system bars
// at its root instead, and paints what is under them.

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'theme.dart';
import '../platform/os.dart';

/// Overrides whether the app keeps out of the system bars (tests).
@visibleForTesting
bool? debugKeepsOutOfSystemBars;

bool get keepsOutOfSystemBars => debugKeepsOutOfSystemBars ?? (!kIsWeb && Os.isAndroid);

/// Lays [child] out clear of the status bar, the navigation bar and the
/// display cutouts. What is under the status bar takes the app bars' color,
/// what is under the navigation bar the page's; the bars' icons are drawn to
/// show on them.
class SystemBars extends StatelessWidget {
  const SystemBars({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!keepsOutOfSystemBars) return child;
    final p = Palette.of(context);
    Brightness iconsOn(Color c) => c.computeLuminance() > 0.5 ? Brightness.dark : Brightness.light;
    final mq = MediaQuery.of(context);
    // With the keyboard up the bottom is the keyboard's, which covers the
    // navigation bar and which the pages already make room for.
    final pad = mq.padding.copyWith(bottom: (mq.padding.bottom - mq.viewInsets.bottom).clamp(0, double.infinity));
    final inside = mq.copyWith(
      // The pages size themselves by the screen (a dialog's height, a
      // sheet's share): the screen they see is the part they get.
      size: Size(
        (mq.size.width - pad.horizontal).clamp(0, double.infinity),
        (mq.size.height - pad.vertical).clamp(0, double.infinity),
      ),
      padding: EdgeInsets.zero,
      // Measured from the screen's bottom edge; the app's is above it by
      // what is kept for the navigation bar.
      viewInsets: mq.viewInsets.copyWith(bottom: (mq.viewInsets.bottom - pad.bottom).clamp(0, double.infinity)),
      viewPadding: EdgeInsets.fromLTRB(
        (mq.viewPadding.left - pad.left).clamp(0, double.infinity),
        (mq.viewPadding.top - pad.top).clamp(0, double.infinity),
        (mq.viewPadding.right - pad.right).clamp(0, double.infinity),
        (mq.viewPadding.bottom - pad.bottom).clamp(0, double.infinity),
      ),
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: iconsOn(p.panel),
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        systemNavigationBarIconBrightness: iconsOn(p.bg),
        systemNavigationBarContrastEnforced: false,
      ),
      child: ColoredBox(
        color: p.bg,
        child: Stack(
          children: [
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: pad.top,
              child: ColoredBox(color: p.panel),
            ),
            Positioned.fill(
              child: Padding(
                padding: pad,
                child: MediaQuery(data: inside, child: child),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
