import 'package:flutter/material.dart';

/// v1002: linha entre as ordens em aberto (acima) e as encerradas (abaixo)
/// nas listas de ordens.
class DivisoriaDeEncerradas extends StatelessWidget {
  final String texto;

  const DivisoriaDeEncerradas({super.key, required this.texto});

  @override
  Widget build(BuildContext context) {
    const cor = Color(0x4DFFFFFF);
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 16),
      child: Row(
        children: [
          const Expanded(child: Divider(color: cor, thickness: 1)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Text(
              texto,
              style: const TextStyle(
                color: Color(0x99FFFFFF),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const Expanded(child: Divider(color: cor, thickness: 1)),
        ],
      ),
    );
  }
}
