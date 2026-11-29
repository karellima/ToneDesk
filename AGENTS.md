# ToneDesk: instruções para agentes

ToneDesk é um app de menu bar para macOS (Swift/SwiftUI), fork do FineTune. Projeto: `FineTune.xcodeproj`, scheme `FineTune`. As regras de código e de tempo real estão em [CONTRIBUTING.md](CONTRIBUTING.md).

## Versionamento (SemVer)

Toda mudança que vai para o `main` precisa seguir estas regras. A versão atual está em `MARKETING_VERSION` no `FineTune.xcodeproj/project.pbxproj` e na entrada mais recente do [CHANGELOG.md](CHANGELOG.md). As duas precisam bater.

### Qual número subir

Formato: `MAJOR.MINOR.PATCH`.

- **MAJOR** quando o usuário perde algo ou precisa refazer algo:
  - mudança de bundle ID;
  - configurações que não migram;
  - remoção ou renomeação de uma ação `tonedesk://` ou de um parâmetro dela;
  - remoção de um recurso sem um substituto equivalente.
- **MINOR** para um recurso novo ou uma mudança de comportamento visível que não quebra nada. Exemplos: novo controle, novo processador de DSP, nova ação de URL, um recurso trocado por um equivalente melhor. Quando sobe o MINOR, o PATCH volta para 0.
- **PATCH** para correções de bug, ajustes de desempenho e pequenos ajustes de UI ou de texto que não acrescentam recurso.
- **Não muda a versão** quando o commit mexe só em docs, testes, CI ou refatoração interna, sem efeito para o usuário. Esses commits podem ficar acumulados em `[Unreleased]`.

Se um release junta vários tipos de mudança, vale o maior deles.

### Fluxo de cada mudança

1. Faça a mudança com commits no padrão Conventional Commits (`feat(...)`, `fix(...)`, `ui(...)`, `docs(...)`, `test(...)`, `chore(...)`). Para mudança que quebra compatibilidade, use `!` ou o rodapé `BREAKING CHANGE:`.
2. Registre a mudança em `## [Unreleased]` no `CHANGELOG.md`, em português, nas seções `Quebra de compatibilidade`, `Adicionado`, `Alterado`, `Removido` e `Corrigido`. Escreva do ponto de vista do usuário, não do código.
3. Na hora do release:
   - Troque `[Unreleased]` por `[X.Y.Z] - AAAA-MM-DD` e crie um `[Unreleased]` novo e vazio acima.
   - Adicione o link de comparação no fim do arquivo: `[X.Y.Z]: https://github.com/karellima/ToneDesk/compare/vANTERIOR...vX.Y.Z`.
   - No `project.pbxproj`, atualize **todas** as ocorrências de `MARKETING_VERSION` para `X.Y.Z` e de `CURRENT_PROJECT_VERSION` para o build anterior + 1.
   - Rode os testes (`xcodebuild test -scheme FineTune -destination 'platform=macOS' -only-testing:FineTuneTests`).
   - Faça um commit `chore(release): vX.Y.Z`.
   - Crie uma tag anotada nesse commit: `git tag -a vX.Y.Z -m "ToneDesk X.Y.Z — resumo"`.
4. No push, mande só a tag nova: `git push origin main vX.Y.Z`. **Nunca use `git push --tags`**, porque as tags `v1.0.0` a `v1.9.0` do repositório local são do FineTune original (remote `upstream`) e não devem ir para o `origin`.

### Histórico

| Versão | O que marcou |
|---|---|
| 1.0.0 a 1.9.0 | FineTune original (upstream) |
| 1.10.0 | AutoEQ com 64 filtros, biblioteca de perfis, A/B |
| 2.0.0 | Rebrand para ToneDesk (novo bundle ID, `tonedesk://`) |
| 2.1.0 | Track Leveler por app |
