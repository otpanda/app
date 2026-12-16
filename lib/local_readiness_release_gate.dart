// Release diagnostics are only for an explicit Android build on the normal API.
// This flag presents existing local outcomes; it grants no access or authority.
bool allowsStatusOnlyReleaseDiagnostic({
  required bool release,
  required bool android,
  required bool enabled,
  required bool defaultOrigin,
}) => release && android && enabled && defaultOrigin;
