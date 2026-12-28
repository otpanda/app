import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import 'account_security/listenable_projection.dart';
import 'service_directory.dart';

/// The 36px rounded tile used on code tiles and entry rows. Cosmetic only: a
/// logo from the 2FA Directory when the service name matches one catalogue
/// row exactly (trimmed, case-folded, never a substring), else the first
/// letter. A familiar logo is not a verified identity and never feeds
/// autofill or code release. The letter shows first and stays on any
/// failure, so the tile never changes size when a logo arrives.
class ServiceAvatar extends StatefulWidget {
  final String service;

  /// Immutable scanned issuer, separate from the editable display name.
  final String? issuer;

  /// Persisted identity, when the entry has one. Wins over the label.
  final String? serviceId, websiteHost;
  final Color color;
  final Color ink;
  final double fontSize;
  final ServiceDirectory? directory;
  const ServiceAvatar({
    super.key,
    required this.service,
    this.issuer,
    this.serviceId,
    this.websiteHost,
    required this.color,
    required this.ink,
    this.fontSize = 14,
    this.directory,
  });
  @override
  State<ServiceAvatar> createState() => _ServiceAvatarState();
}

typedef _LogoScope = ({
  ServiceDirectory directory,
  String name,
  String? serviceId,
  String? websiteHost,
});

final _serviceIcon = Provider.autoDispose.family<String?, _LogoScope>(
  (ref, args) => watchProjection(
    ref,
    args.directory,
    () => args.directory
        .resolve(
          serviceId: args.serviceId,
          host: args.websiteHost,
          name: args.name,
        )
        ?.icon,
  ),
);

final _serviceLogo = FutureProvider.autoDispose.family<LogoImage?, _LogoScope>((
  ref,
  args,
) {
  final icon = ref.watch(_serviceIcon(args));
  if (icon == null) {
    // No catalogue row for this name. The brand's own logo by exact name is
    // still available, and the letter stays until it arrives or fails.
    final cached = args.directory.cachedFallbackLogo(args.name);
    if (cached != null) return cached;
    return args.directory.fallbackLogo(args.name);
  }
  final cached = args.directory.cachedLogo(icon);
  if (cached != null) return cached;
  return args.directory.logo(icon);
}, retry: (_, _) => null);

class _ServiceAvatarState extends State<ServiceAvatar> {
  final _providers = ProviderContainer();
  late _LogoScope _bound;
  late ProviderSubscription<AsyncValue<LogoImage?>> _logo;

  _LogoScope get _scope => (
    directory: widget.directory ?? ServiceDirectory.instance,
    name: widget.issuer ?? widget.service,
    serviceId: widget.serviceId,
    websiteHost: widget.websiteHost,
  );

  @override
  void initState() {
    super.initState();
    _watch(_scope);
  }

  void _watch(_LogoScope args) {
    _bound = args;
    unawaited(args.directory.ensureLoaded());
    _logo = _providers.listen(_serviceLogo(args), (_, _) {
      if (mounted && args == _bound) setState(() {});
    });
  }

  @override
  void didUpdateWidget(ServiceAvatar old) {
    super.didUpdateWidget(old);
    final current = _scope;
    if (current != _bound) {
      _logo.close();
      _watch(current);
    }
  }

  @override
  void dispose() {
    _logo.close();
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final logo = _logo.read().asData?.value;
    return Container(
      width: 36,
      height: 36,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: logo != null ? Colors.white : widget.color,
        borderRadius: BorderRadius.circular(10),
      ),
      child: logo != null ? _image(logo) : _letter(),
    );
  }

  Widget _letter() => Text(
    widget.service.isEmpty ? '?' : widget.service[0].toUpperCase(),
    style: TextStyle(
      fontWeight: FontWeight.w800,
      fontSize: widget.fontSize,
      color: widget.ink,
    ),
  );

  Widget _image(LogoImage logo) {
    Widget fallback(BuildContext _, [Object? e, StackTrace? s]) => _letter();
    return Padding(
      padding: const EdgeInsets.all(6),
      child: ExcludeSemantics(
        child: logo.kind == LogoKind.svg
            ? SvgPicture.memory(
                logo.bytes,
                width: 24,
                height: 24,
                fit: BoxFit.contain,
                errorBuilder: (c, e, s) => fallback(c),
              )
            : Image.memory(
                logo.bytes,
                width: 24,
                height: 24,
                cacheWidth: 72,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.medium,
                gaplessPlayback: true,
                errorBuilder: (c, e, s) => fallback(c),
              ),
      ),
    );
  }
}
