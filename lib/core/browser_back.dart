import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import 'browser_history_none.dart' if (dart.library.js_interop) 'browser_history_web.dart' as impl;

/// The browser's Back closes what's open over the page (a menu, a dialog, a page without an address of its own), as
/// Android's does. The browser only knows addresses: a menu isn't one, so Back changed the page underneath, or left
/// Encore. So a menu that opens adds the page's own entry to the browser's history once more. Back then arrives at
/// the page that's already there, which is the sign to close the menu. An entry whose menu was closed another way
/// is passed over.
class BrowserBack extends NavigatorObserver with WidgetsBindingObserver {
  BrowserBack({this.goBack = impl.goBack, this.historyPlace = impl.historyPlace});

  final void Function() goBack;

  /// The number of the entry the browser is at (they count up).
  final int? Function() historyPlace;

  late final RouteInformationProvider _address;

  /// What's open without an address, oldest first, and the page it was opened on.
  final _open = <(Route<dynamic>, RouteInformation)>[];

  /// The entries right before this one that are this page's too, as far as known.
  int _spare = 0;
  int? _place;

  /// Before the router's first page is built, so that this hears of Back before the router does.
  void attach(GoRouter router) {
    _address = router.routeInformationProvider;
    WidgetsBinding.instance.addObserver(this);
  }

  void dispose() => WidgetsBinding.instance.removeObserver(this);

  static bool _same(RouteInformation a, RouteInformation b) =>
      a.uri == b.uri && const DeepCollectionEquality().equals(a.state, b.state);

  List<Route<dynamic>> get _here {
    // (nothing is said of what goes away together with its part of the app: signing out with a menu open)
    _open.removeWhere((o) => !o.$1.isActive);
    return [
      for (final (route, page) in _open)
        if (_same(page, _address.value)) route,
    ];
  }

  // ── What opens and closes ──
  void _opened(Route<dynamic> route) {
    if (route.settings is Page) {
      _spare = 0;
      return;
    }
    void note() {
      if (!route.isActive) return; // closed already
      if (_address.value.state is! Map) {
        // the router tells the browser about a page after the frame it's first drawn in
        WidgetsBinding.instance.addPostFrameCallback((_) => note());
        return;
      }
      _open.add((route, _address.value));
      _makeRoom();
    }

    note();
  }

  void _closed(Route<dynamic> route) {
    if (route.settings is Page) _spare = 0;
    _open.removeWhere((o) => o.$1 == route);
  }

  Future<void> _makeRoom() async {
    final page = _address.value;
    for (final open = _here.length; _spare < open;) {
      _spare++;
      SystemNavigator.selectMultiEntryHistory();
      await SystemNavigator.routeInformationUpdated(uri: page.uri, state: page.state);
    }
    _place = historyPlace();
  }

  @override
  void didPush(Route route, Route? previousRoute) => _opened(route);
  @override
  void didPop(Route route, Route? previousRoute) => _closed(route);
  @override
  void didRemove(Route route, Route? previousRoute) => _closed(route);
  @override
  void didReplace({Route? newRoute, Route? oldRoute}) {
    if (oldRoute != null) _closed(oldRoute);
    if (newRoute != null) _opened(newRoute);
  }

  // ── Back (or Forward) in the browser ──
  @override
  Future<bool> didPushRouteInformation(RouteInformation routeInformation) {
    final place = historyPlace();
    final forward = place != null && _place != null && place > _place!;
    _place = place;
    final here = _here;
    if (!_same(routeInformation, _address.value)) {
      // another page: the router shows it, without what was open over this one
      for (final route in here.reversed) {
        route.navigator?.removeRoute(route);
      }
      return SynchronousFuture(false);
    }
    _spare = forward ? _spare + 1 : (_spare > 0 ? _spare - 1 : 0);
    if (here.isNotEmpty) {
      _close(here.last);
    } else if (!forward) {
      goBack();
    }
    return SynchronousFuture(true);
  }

  Future<void> _close(Route<dynamic> route) async {
    await route.navigator?.maybePop();
    if (_here.contains(route)) await _makeRoom(); // it stays (something to save first): Back asks again
  }
}
