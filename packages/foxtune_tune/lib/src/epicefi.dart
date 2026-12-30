/// Older builds identify as rusEFI. Only act on an explicit epicEFI signature.
bool isEpicEfi(String? signature) =>
    signature?.trim().toLowerCase().startsWith('epicefi ') ?? false;
