import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Screens of the navigation rail.
enum HomeTab { status, blocks, settings }

final class HomeTabController extends Notifier<HomeTab> {
  @override
  HomeTab build() => HomeTab.status;

  void select(HomeTab tab) {
    if (tab != state) state = tab;
  }
}

final homeTabProvider = NotifierProvider<HomeTabController, HomeTab>(
  HomeTabController.new,
);
