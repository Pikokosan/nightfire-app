import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/widgets/controller_navigation.dart';

void main() {
  // 593 high is the room a Galaxy Tab A9+ leaves below the status header.
  for (final height in [400.0, 593.0, 1000.0]) {
    testWidgets('every rail destination is reachable at height $height', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(1280, height);
      addTearDown(tester.view.reset);
      int? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ControllerNavigation(
              selectedIndex: 0,
              onSelected: (index) => selected = index,
              pages: [
                for (final _ in ControllerNavigation.destinations)
                  const SizedBox.expand(),
              ],
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
      expect(selected, ControllerNavigation.destinations.length - 1);
    });
  }
}
