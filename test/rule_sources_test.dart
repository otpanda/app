import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'dart:convert';

import 'rules_capability_helpers.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/entry_rule_sources.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/rule_action_dialog.dart';

class Rules implements RuleBridge {
  String state = 'idle';
  int sends = 0, begins = 0, deletes = 0, reads = 0;
  bool empty = false;
  String? activePhrase;
  Completer<void>? readGate, prepareGate, confirmGate;
  String result = 'applied';
  Map<String, dynamic>? preparedTarget;
  @override
  Future<String> rulesCapabilities() async => capability;
  String capability = rulesAvailableJson;
  @override
  Future<String> readRules() async {
    reads++;
    await readGate?.future;
    if (empty) return '{"rules":[]}';
    return jsonEncode({
      'rules': [
        {
          'ruleId': 'r1',
          'entryId': 'entry',
          'sourceId': 'source',
          'sourceLabel': 'Personal Gmail',
          'kind': 'gmail',
          'sender': 'noreply@bank.example',
          'basis': activePhrase == null ? 'template' : 'phrase',
          'phrase': activePhrase,
          'status': 'active',
        },
        {
          'ruleId': 'r2',
          'entryId': 'entry',
          'sourceId': 'source',
          'sourceLabel': 'Personal Gmail',
          'kind': 'gmail',
          'sender': 'notify@shop.example',
          'basis': 'phrase',
          'phrase': 'shop',
          'status': 'paused',
        },
      ],
    });
  }

  @override
  Future<void> deleteRule(String id) async {
    deletes++;
  }

  @override
  Future<String> rulePrepare(String target) async {
    begins++;
    await prepareGate?.future;
    state = 'confirm';
    final t = jsonDecode(target) as Map<String, dynamic>;
    preparedTarget = t;
    return jsonEncode({
      'operation': t['operation'] == 'resume' ? 'rule-resume' : 'rule-edit',
      'entryId': 'entry',
      'label': 'Personal bank',
      'accountName': 'person@example.test',
      'sender': 'notify@shop.example',
      'senderKind': 'email_address',
      'sourceId': 'source',
      'serviceId': 'bank',
      'basis': 'phrase',
      'phrase': 'shop',
      'futureRecipients': 2,
      'futureAutomations': 1,
      'otherAccountRules': 1,
      'resumesPausedRule': true,
      'irreversible': false,
      'proofRequired': true,
    });
  }

  @override
  Future<String> ruleConfirm() async {
    sends++;
    await confirmGate?.future;
    state = result;
    return state;
  }

  @override
  Future<String> ruleReconcile() async => state;
  @override
  String get ruleState => state;
  @override
  void ruleDismiss() {
    state = 'idle';
  }
}

void main() {
  setUpAll(() async {
    for (final family in ['Roboto', 'Figtree']) {
      final loader = FontLoader(family)
        ..addFont(
          Future.value(
            ByteData.sublistView(
              File('assets/fonts/Figtree-400.ttf').readAsBytesSync(),
            ),
          ),
        );
      await loader.load();
    }
  });
  testWidgets(
    'persistent source controls distinguish paused, no mutation until review and confirmation',
    (t) async {
      final b = Rules();
      await t.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: 'Figtree'),
          home: Scaffold(
            body: EntryRuleSources(bridge: b, entryId: 'entry'),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Resume'), findsOneWidget);
      expect(find.text('Change match'), findsOneWidget);
      expect(b.sends, 0);
      await t.tap(find.text('Resume'));
      await t.pumpAndSettle();
      expect(
        find.textContaining('2 recipients and 1 automation grant'),
        findsOneWidget,
      );
      expect(b.sends, 0);
      await t.tap(find.text('Confirm with passkey'));
      await t.pumpAndSettle();
      expect(b.sends, 1);
      expect(
        find.text('Rule confirmed for future matching codes.'),
        findsOneWidget,
      );
    },
  );
  testWidgets('matching draft prepares only the latest reviewed phrase', (
    t,
  ) async {
    final b = Rules()..activePhrase = 'shop';
    final capture = Platform.environment['RULES_SHOTS'] != null;
    final key = GlobalKey();
    if (capture) await t.binding.setSurfaceSize(const Size(390, 760));
    addTearDown(() async {
      if (capture) await t.binding.setSurfaceSize(null);
    });
    await t.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: 'Figtree'),
          home: Scaffold(
            body: EntryRuleSources(bridge: b, entryId: 'entry'),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final change = find.text('Change match').last;
    await t.tap(change);
    await t.pumpAndSettle();
    expect(
      t.widget<TextField>(find.byType(TextField)).controller?.text,
      'shop',
    );
    await t.enterText(find.byType(TextField), 'Canceled');
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(b.begins, 0);
    await t.tap(change);
    await t.pumpAndSettle();
    expect(find.text('Canceled'), findsNothing);
    await t.enterText(find.byType(TextField), '  Weekend Sale  ');
    if (capture) {
      await t.pumpAndSettle();
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await t.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('/downloads/otp669-rule-matching-draft.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }
    await t.tap(find.text('Review change'));
    await t.pumpAndSettle();
    expect(b.preparedTarget?['phrase'], 'weekend sale');
    expect(b.sends, 0);
  });

  testWidgets(
    'unknown reopen never begins a replacement and paused result never says confirmed',
    (t) async {
      final b = Rules()..state = 'unknown';
      await t.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: 'Figtree'),
          home: Scaffold(
            body: RuleActionDialog(
              bridge: b,
              target: const {
                'operation': 'resume',
                'entryId': 'entry',
                'ruleId': 'r2',
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(b.begins, 0);
      expect(find.text('Check status'), findsOneWidget);
      expect(find.text('Confirm with passkey'), findsNothing);
    },
  );
  testWidgets('late rules from a replaced Details binding never render', (
    t,
  ) async {
    final initial = Rules()..readGate = Completer<void>();
    final replacement = Rules()..empty = true;
    final content = <bool>[];
    Future<void> mount(Rules bridge) => t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EntryRuleSources(
            bridge: bridge,
            entryId: 'entry',
            onHasContent: content.add,
          ),
        ),
      ),
    );
    await mount(initial);
    expect(initial.reads, 1);
    expect(find.text('Loading matching rules...'), findsOneWidget);
    await mount(replacement);
    initial.readGate!.complete();
    await t.pumpAndSettle();
    expect(replacement.reads, 1);
    expect(find.text('No saved email or SMS rules.'), findsOneWidget);
    expect(find.textContaining('@bank.example'), findsNothing);
    expect(content, isNot(contains(true)));
  });

  testWidgets(
    'open delete confirmation cannot act on a replaced rules binding',
    (t) async {
      final initial = Rules();
      final replacement = Rules()..empty = true;
      Future<void> mount(Rules bridge) => t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EntryRuleSources(bridge: bridge, entryId: 'entry'),
          ),
        ),
      );
      await mount(initial);
      await t.pumpAndSettle();
      await t.tap(find.text('Delete rule').first);
      await t.pumpAndSettle();
      expect(find.text('Delete matching rule?'), findsOneWidget);
      await mount(replacement);
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, 'Delete rule'));
      await t.pumpAndSettle();
      expect(initial.deletes, 0);
      expect(replacement.deletes, 0);
    },
  );

  testWidgets('a replaced rule target drops an already running preparation', (
    t,
  ) async {
    final b = Rules()..prepareGate = Completer<void>();
    Future<void> mount(String ruleId) => t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RuleActionDialog(
            bridge: b,
            target: {
              'operation': 'resume',
              'entryId': 'entry',
              'ruleId': ruleId,
            },
          ),
        ),
      ),
    );
    await mount('r1');
    expect(b.begins, 1);
    await mount('r2');
    b.prepareGate!.complete();
    await t.pumpAndSettle();
    expect(b.begins, 1);
    expect(b.sends, 0);
    expect(find.textContaining('Session changed'), findsOneWidget);
    expect(find.text('Confirm with passkey'), findsNothing);
  });

  testWidgets(
    'one queued rule confirmation preserves the applied-no-details receipt',
    (t) async {
      final b = Rules()
        ..confirmGate = Completer<void>()
        ..result = 'applied-unavailable';
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RuleActionDialog(
              bridge: b,
              target: const {
                'operation': 'resume',
                'entryId': 'entry',
                'ruleId': 'r2',
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final action = t
          .widget<FilledButton>(find.byType(FilledButton))
          .onPressed!;
      action();
      action();
      await t.pump();
      expect(b.sends, 1);
      b.confirmGate!.complete();
      await t.pumpAndSettle();
      expect(
        find.textContaining(
          'Rule change was applied. Its details could not be loaded',
        ),
        findsOneWidget,
      );
      expect(find.text('Done'), findsOneWidget);
      expect(find.text('Check status'), findsNothing);
    },
  );

  testWidgets('rules source and confirmation visual evidence390and1280', (
    t,
  ) async {
    final b = Rules();
    for (final width in [390.0, 1280.0]) {
      t.view.physicalSize = Size(width, 900);
      t.view.devicePixelRatio = 1;
      final key = GlobalKey();
      await t.pumpWidget(
        RepaintBoundary(
          key: key,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(fontFamily: 'Figtree'),
            home: Scaffold(
              appBar: AppBar(title: const Text('Account Sources')),
              body: Padding(
                padding: const EdgeInsets.all(24),
                child: EntryRuleSources(bridge: b, entryId: 'entry'),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      if (width == 390 && Platform.environment['RULES_SHOTS'] != null) {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('/downloads/otp669-rules-sources.png')
              .writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }
      await t.tap(find.text('Resume'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      if (width == 390 && Platform.environment['RULES_SHOTS'] != null) {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('/downloads/otp669-rule-confirmation.png')
              .writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }
      await t.tap(find.text('Close'));
      await t.pumpAndSettle();
    }
    t.view.resetPhysicalSize();
    t.view.resetDevicePixelRatio();
  });
}
