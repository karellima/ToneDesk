# Changelog

Todas as mudanças relevantes do ToneDesk ficam registradas aqui.

O formato segue o [Keep a Changelog](https://keepachangelog.com/pt-BR/1.1.0/), e as versões seguem o [Versionamento Semântico](https://semver.org/lang/pt-BR/) (`MAJOR.MINOR.PATCH`).

O ToneDesk é um fork do [FineTune](https://github.com/ronitsingh10/FineTune). As versões `1.0.0` a `1.9.0` são do projeto original. A numeração do ToneDesk continua a partir delas.

## [Unreleased]

## [2.2.0] - 2026-12-19

### Adicionado
- Em Profiles, a comparação A/B pode medir três segundos da reprodução atual e ajustar os dois perfis pelo LUFS do mesmo trecho. A estimativa com ruído rosa continua disponível.
- As Quick Configs agora guardam também o equalizador de dez bandas por aplicativo.

### Corrigido
- O limitador verifica picos entre amostras mesmo em blocos de baixa amplitude e mantém a mesma resposta ao variar o tamanho do bloco.
- O Track Leveler deixa de amplificar introduções medidas abaixo de −40 LUFS durante a aquisição e libera o ganho positivo ao detectar silêncio entre faixas.
- O nivelador e o limitador passam a entrar e sair juntos. A preparação das tabelas de áudio ocorre antes do primeiro bloco para reduzir o risco de estalos.
- As cenas restauram a equalização neutra do dispositivo e recuperam o nivelamento salvo mesmo se o aplicativo estava fechado ao criar a cena.

## [2.1.0] - 2026-11-29

### Adicionado
- **Track Leveler por app.** Faz o nivelamento de volume no estilo ReplayGain, em tempo real e separado para cada app:
  - Medidor de loudness ITU-R BS.1770-4 com gating, com valores momentâneo, de curto prazo e integrado.
  - Máquina de estados que mede cada faixa por 8 a 16 s e depois trava o ganho. Com o ganho travado, ele só pode descer.
  - Detecção de troca de faixa pelo silêncio entre músicas e por micro-gaps de 40 a 350 ms quando você pula de faixa.
  - Proteção para trechos muito baixos: abaixo de -40 LUFS não há boost.
  - Alvos de -18, -16 e -14 LUFS (padrão -16), com boost de até +9 dB e corte de até -14 dB.
  - Continua acompanhando o áudio quando o app está mutado, para não estourar o volume ao desmutar.
- **Limiter True-Peak com lookahead de 5 ms** (teto de -0,3 dBTP). Só é ativado nos apps com o Track Leveler ligado.
- Seção Track Leveler no painel de EQ do app, com status ao vivo e botão Unlock, e um badge `LVL` na linha do app.
- O Track Leveler é salvo por app, nas Quick Configs e nas ações de URL `tonedesk://set-leveler` e `tonedesk://toggle-leveler`.

### Alterado
- O toggle "Loudness Compensation" agora liga só a curva ISO 226. Antes ele também ligava o nivelador global.
- O medidor de pico agora considera todos os canais, e não só o primeiro.

### Removido
- O Loudness Equalizer global foi substituído pelo Track Leveler por app. Quem usava o nivelador global precisa ligar o Track Leveler nos apps desejados.

## [2.0.0] - 2026-11-22

### Quebra de compatibilidade
- **Rebrand de FineTune para ToneDesk.** O bundle ID agora é `com.karel.ToneDesk`, então as configurações do FineTune não são migradas.
- O URL scheme mudou de `finetune://` para `tonedesk://`. Atalhos e automações antigos precisam ser atualizados.
- A atualização automática pelo Sparkle e a aba Updates foram removidas.

### Adicionado
- EQ paramétrico global com gráfico interativo de 20 Hz a 20 kHz.
- Quick Configs (cenas de áudio).
- Controles de estéreo: balanço, mono e inversão L/R.
- Limite de volume máximo e modo Bluetooth só de saída.
- Popup fixável, VU meter ao vivo e porcentagem de volume na barra de menu, e menu com clique direito no ícone de status.
- Novo ícone do app e ícone template para a barra de menu.

### Alterado
- Redesign das telas de Ajustes (General, Audio, Shortcuts, About, Profiles), do popup e do painel de EQ.
- Comparação A/B redesenhada, com cards clicáveis e gráfico de sobreposição e de diferença.
- A lista de perfis ganhou busca, colunas alinhadas e uma tabela de filtros lado a lado.
- README, guias, CONTRIBUTING e capturas de tela atualizados para o ToneDesk.

### Corrigido
- Roteamento do scroll no ícone e do Option/clique do meio na barra de menu.
- Layout dos badges no modo compacto e espaçamento do slider Q no painel de EQ.

## [1.10.0] - 2026-11-20

### Adicionado
- AutoEQ com até 64 filtros (antes eram 10) e diagnóstico de importação, que mostra erros e avisos linha a linha.
- Biblioteca persistente de perfis AutoEQ.
- Comparação A/B com nivelamento de volume entre os perfis.
- Crossfade ao trocar de perfil, feito na thread de áudio.
- Fallback do AutoEQ pelo nome do dispositivo, para que dispositivos USB que mudam de UID mantenham o perfil.
- Atalhos para trocar de perfil e alternar o A/B.

### Alterado
- Schema de configurações v13, com backup automático da versão anterior.
- Perfis importados são aplicados exatamente como foram escritos em qualquer sample rate, como no Equalizer APO e no REW.

### Corrigido
- Os taps são recriados quando qualquer dispositivo de saída muda de sample rate.
- O modo de preamp do AutoEQ é mantido no tap secundário.

[2.2.0]: https://github.com/karellima/ToneDesk/compare/v2.1.0...v2.2.0
[2.1.0]: https://github.com/karellima/ToneDesk/compare/v2.0.0...v2.1.0
[2.0.0]: https://github.com/karellima/ToneDesk/compare/v1.10.0...v2.0.0
[1.10.0]: https://github.com/karellima/ToneDesk/compare/v1.9.0...v1.10.0
