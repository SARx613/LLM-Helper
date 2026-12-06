# Extension Firefox (MV3)

Manifest adapté pour Firefox 128+ (utilise `background.scripts` et `browser_specific_settings.gecko` avec `data_collection_permissions: ["none"]`).

## Générer le zip prêt à signer

```bash
./build.sh --zip
# Génère dist/LLM-Helper-Firefox.zip
```

## Installer dans Firefox

- **Installation permanente (recommandé)** :
  1. Aller sur https://addons.mozilla.org/developers/addon/submit/distribution
  2. Choisir **Par vos propres moyens** (*On your own* / non listé) et envoyer `dist/LLM-Helper-Firefox.zip` (changer l'ID `gecko.id` si besoin d'unicité).
  3. Télécharger le `.xpi` signé et le glisser dans Firefox.
  4. Dans `about:addons` → **LLM Helper Bridge** → **Permissions**, vérifier que les accès aux sites sont activés.
- **Test temporaire** : charger le dossier assemblé via `about:debugging#/runtime/this-firefox` → *Charger un module complémentaire temporaire*.
