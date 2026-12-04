import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/entry_domains.dart';

// Pure entry-domain rules from the closed native-candidate branch, still
// current against lib/entry_domains.dart. The dialog and shell coverage lives
// in entry_domains_dialog_test.dart; the shell's Websites entry is deferred.
void main() {
  group('normalizeEntryDomain', () {
    test('accepts exact hosts, bare or https, lowercased', () {
      expect(normalizeEntryDomain('Example.com'), 'example.com');
      expect(
        normalizeEntryDomain(' https://Login.Example.co.uk/ '),
        'login.example.co.uk',
      );
      expect(
        normalizeEntryDomain('xn--bcher-kva.example'),
        'xn--bcher-kva.example',
      );
      expect(normalizeEntryDomain('a-b.example.test'), 'a-b.example.test');
    });
    test('never implies a parent or subdomain', () {
      expect(normalizeEntryDomain('www.example.com'), 'www.example.com');
      expect(normalizeEntryDomain('*.example.com'), isNull);
      expect(normalizeEntryDomain('.example.com'), isNull);
      expect(normalizeEntryDomain('example.com.'), isNull);
    });
    test('rejects everything that is not a bare public https host', () {
      for (final bad in [
        '',
        '   ',
        'localhost',
        'example',
        'http://example.com',
        'ftp://example.com',
        'example.com:8443',
        'user@example.com',
        'https://user:pw@example.com',
        'example.com/login',
        'https://example.com/login',
        'https://example.com?x=1',
        'example.com#x',
        '192.168.1.1',
        '10.0.0.1',
        '1.2.3.4',
        'printer.local',
        'a.localhost',
        'host.internal',
        'exa mple.com',
        'exämple.com',
        '-bad.example.com',
        'bad-.example.com',
        'a..b.com',
        'exa_mple.com',
        '${'a' * 64}.com',
        '${'a.' * 130}com',
      ]) {
        expect(normalizeEntryDomain(bad), isNull, reason: bad);
      }
    });
  });

  group('parseEntryDomains', () {
    test('reads the associations shape', () {
      final m = parseEntryDomains(
        jsonEncode({
          'associations': [
            {
              'entryId': 'a',
              'domains': ['example.com', 'b.example.com'],
            },
            {'entryId': 'b', 'domains': []},
          ],
        }),
      );
      expect(m, {
        'a': ['example.com', 'b.example.com'],
        'b': [],
      });
    });
    test('any odd shape throws instead of reading as no websites', () {
      for (final bad in [
        '[]',
        '{}',
        '{"associations":{}}',
        '{"associations":[1]}',
        '{"associations":[{"entryId":"a"}]}',
        '{"associations":[{"entryId":"a","domains":["*.x.com"]}]}',
        '{"associations":[{"entryId":"a","domains":["EXAMPLE.com"]}]}',
        '{"associations":[{"entryId":"a","domains":["a.com","a.com"]}]}',
        '{"associations":[{"entryId":"a","domains":[]},{"entryId":"a","domains":[]}]}',
        'not json',
      ]) {
        expect(
          () => parseEntryDomains(bad),
          throwsFormatException,
          reason: bad,
        );
      }
    });
  });

  group('entryDomainsBody / entryDomainsConfirmed', () {
    test('exact keys, normalized, de-duplicated; invalid gives null', () {
      expect(entryDomainsBody('a', ['A.com', 'a.com', 'b.org']), {
        'entryId': 'a',
        'domains': ['a.com', 'b.org'],
      });
      expect(entryDomainsBody('a', []), {'entryId': 'a', 'domains': []});
      expect(
        entryDomainsBody('a', [
          for (var i = 0; i < 32; i++) 'a$i.com',
        ])!['domains'],
        hasLength(32),
      );
      expect(entryDomainsBody('a', ['*.a.com']), isNull);
      expect(entryDomainsBody('a b', ['a.com']), isNull);
      expect(
        entryDomainsBody('a', [for (var i = 0; i < 33; i++) 'a$i.com']),
        isNull,
      );
    });
    test('confirms only 200 with ok:true or the exact echoed list', () {
      expect(entryDomainsConfirmed(200, '{"ok":true}', ['a.com']), isTrue);
      expect(
        entryDomainsConfirmed(200, '{"domains":["a.com"]}', ['a.com']),
        isTrue,
      );
      expect(
        entryDomainsConfirmed(200, '{"domains":["b.com"]}', ['a.com']),
        isFalse,
      );
      expect(entryDomainsConfirmed(200, '{}', ['a.com']), isFalse);
      expect(entryDomainsConfirmed(200, '[]', ['a.com']), isFalse);
      expect(entryDomainsConfirmed(200, 'x', ['a.com']), isFalse);
      expect(entryDomainsConfirmed(204, '{"ok":true}', ['a.com']), isFalse);
      expect(entryDomainsConfirmed(500, '{"ok":true}', ['a.com']), isFalse);
    });
  });
}
