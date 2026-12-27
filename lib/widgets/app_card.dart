/*
 * FLauncher
 * Copyright (C) 2021  Étienne Fesser
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

import 'dart:math';
import 'dart:async';

import 'package:flauncher/actions.dart';
import 'package:flauncher/app_image_type.dart';
import 'package:flauncher/providers/apps_service.dart';
import 'package:flauncher/providers/hotel_mode_service.dart';
import 'package:flauncher/providers/launcher_state.dart';
import 'package:flauncher/providers/settings_service.dart';
import 'package:flauncher/widgets/application_info_panel.dart';
import 'package:flauncher/widgets/focus_keyboard_listener.dart';
import 'package:flauncher/providers/notifications_service.dart';
import 'package:flauncher/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/app.dart';
import '../models/category.dart';

const _validationKeys = [LogicalKeyboardKey.select, LogicalKeyboardKey.enter, LogicalKeyboardKey.gameButtonA];
const _cancelKeys = [LogicalKeyboardKey.escape, LogicalKeyboardKey.goBack, LogicalKeyboardKey.gameButtonB];

class AppCard extends StatefulWidget
{
  final App application;
  final Category category;
  final bool autofocus;
  final void Function(AxisDirection) onMove;
  final VoidCallback onMoveEnd;
  final VoidCallback? onMoveCancel;
  final bool handleUpNavigationToSettings;
  final bool isFirstInRow;
  final bool isLastInRow;

  const AppCard({
    super.key,
    required this.application,
    required this.category,
    required this.autofocus,
    required this.onMove,
    required this.onMoveEnd,
    this.onMoveCancel,
    this.handleUpNavigationToSettings = false,
    this.isFirstInRow = false,
    this.isLastInRow = false,
  });

  @override
  State<AppCard> createState() => _AppCardState();
}

class _AppCardState extends State<AppCard> with SingleTickerProviderStateMixin {
  bool _moving = false;
  bool _clicked = false;
  late FocusNode _focusNode;
  int _seenBannerVersion = 0;

  late Future<(AppImageType, ImageProvider)> _appImageLoadFuture;

  double _bumpDirection = 0;
  late final AnimationController _bumpController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  late final Animation<double> _bumpAnimation = TweenSequence<double>([
    TweenSequenceItem(tween: Tween(begin: 0.0, end: 8.0).chain(CurveTween(curve: Curves.easeOut)), weight: 1),
    TweenSequenceItem(tween: Tween(begin: 8.0, end: 0.0).chain(CurveTween(curve: Curves.easeIn)), weight: 1),
  ]).animate(_bumpController);

  AppsService? _appsService;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();

    _appsService = Provider.of<AppsService>(context, listen: false);
    _appsService!.addListener(_onAppsServiceChanged);

    FocusManager.instance.addHighlightModeListener(_focusHighlightModeChanged);
    _appImageLoadFuture = _loadAppBannerOrIcon(_appsService!);
    _seenBannerVersion = _appsService!.bannerVersion(widget.application.packageName);

    // Check if we need to restore focus/reorder mode after a move
    WidgetsBinding.instance.addPostFrameCallback((_) => _claimPendingReorderFocus());
  }

  @override
  void didUpdateWidget(AppCard oldWidget) {
    super.didUpdateWidget(oldWidget);

    // Only worth a post-frame callback when there actually is a pending claim
    // for this card. Registering one on every rebuild of every card allocated a
    // callback per card per frame, each doing a provider lookup for nothing.
    final appsService = _appsService;
    if (appsService == null) return;
    if (appsService.pendingReorderFocusPackage != widget.application.packageName) return;

    WidgetsBinding.instance.addPostFrameCallback((_) => _claimPendingReorderFocus());
  }

  /// Takes back focus (and reorder mode) after this card was moved.
  void _claimPendingReorderFocus() {
    // The callback runs a frame later, by which time the card may have been
    // scrolled out and disposed — touching its context then throws.
    if (!mounted) return;

    final appsService = _appsService;
    if (appsService == null) return;
    if (appsService.pendingReorderFocusPackage != widget.application.packageName ||
        appsService.pendingReorderFocusCategoryId != widget.category.id) {
      return;
    }

    appsService.clearPendingReorderFocusPackage();
    if (!_focusNode.hasFocus) _focusNode.requestFocus();

    if (!_moving) {
      setState(() {
        _moving = true;
      });
    }
  }

  @override
  void dispose() {
    if (_appsService != null) {
      _appsService!.removeListener(_onAppsServiceChanged);
    }
    FocusManager.instance.removeHighlightModeListener(_focusHighlightModeChanged);
    _bumpController.dispose();
    _focusNode.dispose();

    super.dispose();
  }

  void _onAppsServiceChanged() {
    // Only reload the image when THIS app's custom banner actually changed,
    // instead of on every notify (e.g. launching an app updates lastLaunchedAt
    // and would otherwise reload every card's image needlessly).
    final version = _appsService!.bannerVersion(widget.application.packageName);
    if (version == _seenBannerVersion) return;
    _seenBannerVersion = version;
    setState(() {
      _appImageLoadFuture = _loadAppBannerOrIcon(_appsService!);
    });
  }

  @override
  Widget build(BuildContext context) {
    final bool showAppNames = context.select<SettingsService, bool>((s) => s.showAppNamesBelowIcons);
    final String themes = context.select<SettingsService, String>((s) => s.themes);
    final bool hideHighlightOutlineOnHomescreen = context.select<SettingsService, bool>((s) => s.hideHighlightOutlineOnHomescreen);
    final bool lightMode = context.select<SettingsService, bool>((s) => s.lightMode);
    final bool appSelectorTransitionAnimationEnabled = !lightMode &&
        context.select<SettingsService, bool>((s) => s.appSelectorTransitionAnimationEnabled);
    final Duration pressDuration = lightMode ? Duration.zero : const Duration(milliseconds: 150);

    BorderRadius borderRadius;
    BorderRadius innerBorderRadius;

    switch (themes) {
      case 'premium':
        borderRadius = BorderRadius.circular(16);
        innerBorderRadius = BorderRadius.circular(14);
        break;
      case 'classic':
        borderRadius = BorderRadius.zero;
        innerBorderRadius = BorderRadius.zero;
        break;
      case 'capsule':
        borderRadius = BorderRadius.circular(100);
        innerBorderRadius = BorderRadius.circular(98);
        break;
      case 'modern':
      default:
        borderRadius = BorderRadius.circular(8);
        innerBorderRadius = BorderRadius.circular(6);
        break;
    }

    return FocusKeyboardListener(
      onPressed: (key) => _onPressed(context, key),
      onLongPress: (key) => _onLongPress(context, key),
      builder: (context) {
        final bool shouldHighlight = _shouldHighlight(context);

        return AnimatedBuilder(
          animation: _bumpAnimation,
          builder: (context, child) {
            return Transform.translate(
              offset: Offset(_bumpAnimation.value * _bumpDirection, 0),
              child: child,
            );
          },
          child: AnimatedScale(
          scale: _clicked ? 0.9 : 1.0,
          duration: pressDuration,
          curve: Curves.easeOutCubic,
          child: AnimatedOpacity(
            // Half transparent means drawing the card off screen first.
            opacity: _clicked && !lightMode ? 0.5 : 1.0,
            duration: pressDuration,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: RepaintBoundary(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          return AnimatedContainer(
                            duration: appSelectorTransitionAnimationEnabled ? const Duration(milliseconds: 200) : Duration.zero,
                            curve: Curves.easeInOut,
                            transformAlignment: Alignment.center,
                            transform: _scaleTransform(context, themes, constraints.maxWidth),
                            // The focus outline lives OUTSIDE this Material.
                            //
                            // Inside it, every repaint of the animated outline
                            // forced the raster thread to redo the antialiased
                            // clip, the elevation shadow and the artwork beneath
                            // them, 60 times a second for as long as the card
                            // held focus. Measured at 37% of a 43% total on the
                            // raster thread alone. Out here it is a thin overlay
                            // on its own layer, and the card's content layer
                            // stays cached.
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                Material(
                          borderRadius: borderRadius,
                          clipBehavior: Clip.antiAlias,
                          elevation: shouldHighlight && !lightMode ? (themes == 'premium' ? 32 : (themes == 'classic' ? 8 : 16)) : 0,
                          // At once, while the card grows. Fading it in meant
                          // computing a different shadow for every frame.
                          animationDuration: Duration.zero,
                          shadowColor: Colors.black,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              Selector<NotificationsService, int>(
                                selector: (_, service) => service.getNotificationCount(widget.application.packageName),
                                builder: (context, count, _) {
                                  if (count <= 0) return const SizedBox.shrink();
                                  return Positioned(
                                    top: 8,
                                    right: 8,
                                    child: IgnorePointer(
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: Colors.red,
                                          borderRadius: BorderRadius.circular(10),
                                          boxShadow: const [
                                            BoxShadow(
                                              color: Colors.black45,
                                              blurRadius: 4,
                                              offset: Offset(0, 2),
                                            ),
                                          ],
                                        ),
                                        constraints: const BoxConstraints(
                                          minWidth: 20,
                                          minHeight: 20,
                                        ),
                                        child: Center(
                                          child: Text(
                                            '$count',
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 12,
                                              fontWeight: FontWeight.bold,
                                              height: 1.0,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                              // Not an InkWell: its focus highlight, though
                              // transparent here, still animated and repainted
                              // the card on every focus change.
                              Focus(
                                focusNode: _focusNode,
                                autofocus: widget.autofocus,
                                onFocusChange: (focused) {
                                  // Only the card *gaining* focus should scroll
                                  // itself into view. Doing it on focus loss too
                                  // meant every d-pad press kicked off two
                                  // competing scroll animations, which is what
                                  // made navigation feel jumpy.
                                  if (!focused) return;
                                  Scrollable.ensureVisible(
                                    context,
                                    // This specific alignment value is not only
                                    // to center the focused card in the row while
                                    // scrolling, but to prevent the topmost category
                                    // title to be hidden by the content above it when
                                    // scrolling from the app bar. How it relates to this,
                                    // I don't know
                                    alignment: 0.5,
                                    curve: Curves.easeInOut,
                                    duration: lightMode ? Duration.zero : const Duration(milliseconds: 100)
                                  );
                                },
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => _onPressed(context, LogicalKeyboardKey.enter),
                                  onLongPress: () => _onLongPress(context, LogicalKeyboardKey.enter),
                                  child: _appImage(),
                                ),
                              ),
                              if (_moving) ..._arrows(),
                              IgnorePointer(
                                // A color, not an Opacity layer: much cheaper to raster with Skia.
                                child: AnimatedContainer(
                                  duration: appSelectorTransitionAnimationEnabled ? const Duration(milliseconds: 200) : Duration.zero,
                                  curve: Curves.easeInOut,
                                  color: Colors.black.withOpacity(shouldHighlight ? 0 : 0.10),
                                ),
                              ),
                            ],
                          ),
                        ),
                                Selector<SettingsService, String>(
                                  selector: (_, settingsService) => settingsService.accentColorHex,
                                  builder: (context, accentColorHex, _) {
                                    final accentColor = _parseAccentColor(accentColorHex);

                                    if (shouldHighlight && !hideHighlightOutlineOnHomescreen) {
                                      if (themes == 'premium') {
                                        return const SizedBox();
                                      }
                                      if (themes == 'classic') {
                                        return IgnorePointer(
                                          child: Stack(
                                            fit: StackFit.expand,
                                            children: [
                                              Container(
                                                decoration: BoxDecoration(
                                                  borderRadius: borderRadius,
                                                  border: Border.all(
                                                    color: accentColor,
                                                    width: 4
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        );
                                      }
                                      {
                                        return IgnorePointer(
                                          child: Stack(
                                            fit: StackFit.expand,
                                            children: [
                                              Container(
                                                decoration: BoxDecoration(
                                                  borderRadius: borderRadius,
                                                  border: Border.all(
                                                    color: accentColor,
                                                    width: 2
                                                  ),
                                                ),
                                              ),
                                              Padding(
                                                padding: const EdgeInsets.all(2),
                                                child: Container(
                                                  decoration: BoxDecoration(
                                                    borderRadius: innerBorderRadius,
                                                    border: Border.all(
                                                      color: Colors.black,
                                                      width: 2
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        );
                                      }
                                    }

                                    return const SizedBox();
                                  },
                                ),
                              ],
                            ),
                      );
                    },
                  ),
                ),
              ),
            ),
            if (showAppNames)
                  Padding(
                    padding: const EdgeInsets.only(top: 8.0),
                    child: Text(
                      widget.application.name,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 12),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                      textAlign: TextAlign.center,
                    ),
                  ),
              ],
            ),
          ),
          ),
        );
      },
    );
  }

  Future<(AppImageType, ImageProvider)> _loadAppBannerOrIcon(AppsService service) async {
    Uint8List bytes = Uint8List(0);

    bytes = await service.getAppBanner(widget.application.packageName);
    AppImageType type = AppImageType.Banner;

    if (bytes.isEmpty) {
      type = AppImageType.Icon;
      bytes = await service.getAppIcon(widget.application.packageName);
    }

    // Cap the decoded resolution so an over-sized banner/icon supplied by an
    // app does not blow up the image cache. The cap is generous enough to stay
    // crisp on a TV card and is a no-op for the usual small assets.
    final cacheWidth = type == AppImageType.Banner ? _bannerDecodeWidth() : 192;
    return (type, ResizeImage(MemoryImage(bytes), width: cacheWidth, policy: ResizeImagePolicy.fit));
  }

  /// The widest a focused card gets on this screen: in a row of the largest
  /// height (238 dp, enlarged) or in a grid of the fewest columns (5). A 720p
  /// interface needs far fewer pixels than the 512 that suit 1080p.
  static int _bannerDecodeWidth() {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) return 512;
    final view = views.first;
    return min(512, max(280 * view.devicePixelRatio, view.physicalSize.width / 5 * 1.15).ceil());
  }

  Widget _appImage()
  {
    App app = widget.application;

    return FutureBuilder(
      future: _appImageLoadFuture,
      builder: (context, snapshot) {
        if (snapshot.hasData) {
          final record = snapshot.data;
          if (record == null) return const SizedBox();

          if (record.$1 == AppImageType.Banner) {
            return Ink.image(image: record.$2, fit: BoxFit.cover);
          }
          else {
            return Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: Ink.image(
                      image: record.$2,
                      height: double.maxFinite,
                    ),
                  ),
                  Flexible(
                    flex: 3,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: Text(
                        app.name,
                        style: Theme.of(context).textTheme.bodySmall,
                        overflow: TextOverflow.ellipsis,
                        maxLines: 3,
                      ),
                    ),
                  ),
                ],
              ),
            );
          }
        }
        else if (snapshot.hasError) {
          return Padding(
            padding: const EdgeInsets.all(8),
            child: Center(
              child: Text(
                app.name,
                style: Theme.of(context).textTheme.bodySmall,
                overflow: TextOverflow.ellipsis,
                maxLines: 3,
              )
            ),
          );
        }
        else {
          // Empty, not a progress indicator: a spinner on every card kept the
          // screen redrawing while the box was busy loading those very images.
          return const SizedBox.expand();
        }
      }
    );
  }

  void _focusHighlightModeChanged(FocusHighlightMode mode)
  {
    if (!mounted) return;
    setState(() { });
  }

  // There is deliberately no focus pulse. A repeating ticker makes Flutter
  // build and composite a frame on every vsync for as long as it runs -- and
  // since a TV always has a card focused, it ran forever. Measured on a Xiaomi
  // Mi TV: 43% CPU with a card focused against 0% with focus anywhere else. The
  // outline is static, and the launcher is idle when the user is. (Its unused
  // AnimationController, one per card, is gone too.)

  bool _shouldHighlight(BuildContext context)
  {
    return FocusManager.instance.highlightMode == FocusHighlightMode.traditional && Focus.of(context).hasFocus;
  }

  static Color _parseAccentColor(String hex) {
    final value = int.tryParse(hex, radix: 16);
    if (value == null) return const Color(0xFF7C4DFF); // Default accent.
    return Color(0xFF000000 | value);
  }

  Matrix4 _scaleTransform(BuildContext context, String theme, double maxWidth) {
    double scale = 1.0;
    if (!_moving && _shouldHighlight(context)) {
      if (theme == 'premium') {
        scale = 1.15;
      } else if (theme == 'classic') {
        scale = 1.0;
      } else {
        scale = 1.1;
      }

      if (maxWidth > 0) {
        // Gap between cards is at least 16px.
        // Limit horizontal expansion to 14px per side to prevent cropping with the next card.
        double maxScale = 1.0 + (28.0 / maxWidth);
        if (scale > maxScale) {
          scale = maxScale;
        }
      }
    }
    return Matrix4.diagonal3Values(scale, scale, 1.0);
  }

  List<Widget> _arrows() {
    final arrows = <Widget>[
      _arrow(Alignment.centerLeft, Icons.keyboard_arrow_left, () {
        widget.onMove(AxisDirection.left);
      }),
      _arrow(Alignment.centerRight, Icons.keyboard_arrow_right, () {
        widget.onMove(AxisDirection.right);
      }),
    ];
    
    // Only show Up/Down arrows for grid layouts
    if (widget.category.type == CategoryType.grid) {
      arrows.add(_arrow(Alignment.topCenter, Icons.keyboard_arrow_up, () {
        widget.onMove(AxisDirection.up);
      }));
      arrows.add(_arrow(Alignment.bottomCenter, Icons.keyboard_arrow_down, () {
        widget.onMove(AxisDirection.down);
      }));
    }

    return arrows;
  }

  Widget _arrow(Alignment alignment, IconData icon, VoidCallback onTap) =>
      Align(
        alignment: alignment,
        child: Ink(
          decoration: ShapeDecoration(
            color: Theme.of(context).primaryColor.withOpacity(0.8),
            shape: CircleBorder()
          ),
          child: SizedBox(
            height: 36,
            width: 36,
            child: IconButton(
              icon: Icon(icon, size: 24),
              onPressed: onTap,
              padding: EdgeInsets.all(0)
            )
          )
        )
      );

  KeyEventResult _onPressed(BuildContext context, LogicalKeyboardKey? key) {
    if (!_moving) {
      if (key == LogicalKeyboardKey.arrowLeft && widget.isFirstInRow) {
        _bumpDirection = -1.0;
        if (!_bumpController.isAnimating) {
          _bumpController.forward(from: 0.0);
        }
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.arrowRight && widget.isLastInRow) {
        _bumpDirection = 1.0;
        if (!_bumpController.isAnimating) {
          _bumpController.forward(from: 0.0);
        }
        return KeyEventResult.handled;
      }
    }

    if (_moving) {

      // A move can rebuild this card elsewhere and dispose this one before the
      // frame ends; ensureVisible on a defunct context throws.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Scrollable.ensureVisible(context,
            alignment: 0.1, duration: const Duration(milliseconds: 100), curve: Curves.easeInOut);
      });
      if (key == LogicalKeyboardKey.arrowLeft) {

        widget.onMove(AxisDirection.left);
      } else if (key == LogicalKeyboardKey.arrowUp) {

        widget.onMove(AxisDirection.up);
      } else if (key == LogicalKeyboardKey.arrowRight) {

        widget.onMove(AxisDirection.right);
      } else if (key == LogicalKeyboardKey.arrowDown) {

        widget.onMove(AxisDirection.down);
      } else if (_validationKeys.contains(key)) {

        setState(() => _moving = false);
        widget.onMoveEnd();
      } else if (_cancelKeys.contains(key)) {

        setState(() => _moving = false);
        widget.onMoveCancel?.call();
        // The same key press must not also trigger the home screen's Back action.
        context.read<LauncherState>().suppressBackNavigation();
      } else {
        return KeyEventResult.ignored;
      }

      return KeyEventResult.handled;
    } else if (_validationKeys.contains(key)) {
      if (!_clicked) {
        setState(() => _clicked = true);
        // Straight away: the press animation plays while the app is starting,
        // instead of holding the start back.
        context.read<AppsService>().launchApp(widget.application);
        // Reset after a short delay so it looks normal when user returns
        Future.delayed(const Duration(milliseconds: 650), () {
          if (mounted) {
            setState(() => _clicked = false);
          }
        });
      }
      return KeyEventResult.handled;
    } else if (key == LogicalKeyboardKey.arrowUp && widget.handleUpNavigationToSettings) {
      Actions.invoke(context, const MoveFocusToSettingsIntent());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _onLongPress(BuildContext context, LogicalKeyboardKey? key) {
    // In hotel mode the app-info panel (App info / Uninstall / reorder) is an
    // escape route to system settings — block it entirely for guests.
    if (context.read<HotelModeService>().enabled) return KeyEventResult.ignored;
    if (!_moving && (key == null || longPressableKeys.contains(key))) {
      _showPanel(context);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _showPanel(BuildContext context) async {
    try {
      final result = await showDialog<ApplicationInfoPanelResult>(
        context: context,
        builder: (context) => ApplicationInfoPanel(
          category: widget.category,
          application: widget.application,
        ),
      );
      if (result == ApplicationInfoPanelResult.reorderApp) {
        setState(() => _moving = true);
      }
    } catch (e, stackTrace) {
      debugPrint('Error showing panel: $e');
      debugPrint('Stack trace: $stackTrace');
    }
  }
}
