import 'package:flutter/material.dart';

/// Reusable focusable icon button with consistent outline focus indicator
class FocusableIconButton extends StatefulWidget {
  final IconData icon;
  final VoidCallback onPressed;
  final FocusNode? focusNode;

  const FocusableIconButton({super.key, required this.icon, required this.onPressed, this.focusNode});

  @override
  State<FocusableIconButton> createState() => _FocusableIconButtonState();
}

class _FocusableIconButtonState extends State<FocusableIconButton> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    return Actions(
      actions: <Type, Action<Intent>>{
        ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onPressed()),
        ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(onInvoke: (_) => widget.onPressed()),
      },
      child: Focus(
        focusNode: widget.focusNode,
        onFocusChange: (hasFocus) => setState(() => _focused = hasFocus),
        child: InkWell(
          onTap: widget.onPressed,
          borderRadius: BorderRadius.circular(8),
          child: Container(
            padding: const EdgeInsets.all(4),  // Match network indicator padding
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: _focused
                ? Border.all(color: Theme.of(context).colorScheme.primary, width: 2)
                : null,
              boxShadow: _focused
                ? const [BoxShadow(color: Colors.black54, blurRadius: 8, spreadRadius: 1)]
                : null,
            ),
            child: Icon(widget.icon,
              shadows: const [
                Shadow(color: Colors.black54, blurRadius: 8, offset: Offset(0, 2))
              ],
            ),
          ),
        ),
      ),
    );
  }
}
