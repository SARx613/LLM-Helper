# LLM Helper

Application macOS (barre de menus) qui suit en temps réel tes coûts équivalents API et tes quotas d'abonnement **Claude**, **Gemini / Antigravity**, **ChatGPT / Codex** et **Mistral**, avec mode **Caffeine / capot fermé** intégré.

100 % local : aucun contenu de conversation ne quitte ta machine.

## Fonctionnalités

- **Suivi multi-sources** :
  - **Local exact** : Claude Code CLI, Claude Desktop (Cowork / Local Agent), Codex CLI, Gemini CLI, Antigravity IDE.
  - **Navigateur** (via l'extension incluse) : Claude.ai (chats + Claude Code Web), ChatGPT, Gemini, Google AI Studio, Mistral.
  - **Usage distant déduit des quotas** : détecte automatiquement les sessions en ligne (Claude Code Web, mobile, autre appareil) à partir de l'évolution de tes pourcentages de quota 5 h et les convertit en coût équivalent.
- **Calibration automatique** : apprend ton ratio `%/\$` et calibre l'estimation web pour Claude, Gemini et OpenAI.
- **Actualisation en 1 clic** + rafraîchissement automatique fréquent (3 s en local, ~30 s pour les quotas).
- **Mises à jour automatiques** : dès qu'une nouvelle version est publiée sur GitHub Releases, un bandeau **Mettre à jour** apparaît dans l'application.
- **Caffeine & capot fermé** : garde ton Mac éveillé pendant les longues sessions d'agents.

## Installation (pour les utilisateurs)

1. Télécharge **`LLM-Helper.zip`** depuis la [dernière release](https://github.com/SARx613/LLM-Helper/releases/latest).
2. Décompresse et glisse **`LLM Helper.app`** dans `/Applications`.
3. Au premier lancement, si macOS bloque l'app non signée : clic droit → **Ouvrir** (ou `xattr -dr com.apple.quarantine "/Applications/LLM Helper.app"`).
4. Clique sur **Installer** dans le bandeau orange pour charger l'extension navigateur (Chrome / Brave) en 3 clics.

## Développement & publication d'une mise à jour

```bash
# Compiler et installer localement
./build.sh --install

# Publier une nouvelle version (tous les utilisateurs recevront le bandeau de mise à jour)
./release.sh 1.2.0 "Améliorations et correctifs"
```
