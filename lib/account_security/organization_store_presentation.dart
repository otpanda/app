import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../organization_contract.dart';

/// The organization document the page displays: tags, pins and the entry
/// ordering. It was a plain field on the page, so only the page could see it
/// and a screen that wanted it had to rebuild the whole page (app#669).
final organizationStore =
    NotifierProvider<OrganizationStoreController, OrganizationStore>(
      OrganizationStoreController.new,
    );

class OrganizationStoreController extends Notifier<OrganizationStore> {
  @override
  OrganizationStore build() => OrganizationStore();

  /// Drops everything this store held, for a retired scope.
  void reset() => state = OrganizationStore();
}
