import 'package:flutter/material.dart';

/// Keeps long vault labels legible at large text sizes and names the secure
/// input for assistive technology.
class VaultSecretField extends StatelessWidget {
  const VaultSecretField({
    super.key,
    required this.controller,
    required this.label,
    this.enabled = true,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final bool enabled;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ExcludeSemantics(
        child: Text(label, style: Theme.of(context).textTheme.bodyLarge),
      ),
      Semantics(
        label: label,
        child: TextField(
          controller: controller,
          enabled: enabled,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          onSubmitted: onSubmitted,
        ),
      ),
    ],
  );
}
