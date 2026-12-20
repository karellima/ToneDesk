<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="Ícone do ToneDesk"/>
</p>

<h1 align="center">ToneDesk</h1>

<p align="center">
  Controle de áudio do macOS na barra de menus: volume por app, saída por app, correção de fones e caixas (AutoEQ/REW) e cenas de áudio com um clique.
</p>

<p align="center">
  macOS 15.4+ · GPL-3.0 · derivado do <a href="https://github.com/ronitsingh10/FineTune">FineTune</a>
</p>

<p align="center">
  <img src="assets/tonedesk-popup.png" alt="Popup do ToneDesk na barra de menus com volume por app e dispositivos de saída" width="420"/>
  <img src="assets/tonedesk-profiles.png" alt="Configurações › Profiles com comparação A/B entre dois perfis de EQ" width="420"/>
</p>

## Recursos

**Volume e saída por app**
- Volume, mudo e balanço L/R independentes para cada app.
- Mande cada app para uma saída diferente (ex.: música no DAC, chamadas no fone Bluetooth).
- Limite de volume máximo por dispositivo, para proteger a audição.
- Mono e inversão L⇄R por dispositivo.
- Nivelador de faixa por app (BS.1770-4 / LUFS): ajusta o ganho nos primeiros segundos e trava para preservar a dinâmica da música (mantendo o ganho do disco inteiro em álbuns *gapless*), com *limiter* True-Peak de *lookahead* — ideal para ligar só no player de música (ex.: Qobuz).

**Equalização**
- EQ paramétrico por dispositivo, editado direto no gráfico de resposta de frequência.
- Perfis AutoEQ / REW / Equalizer APO com até 64 filtros, aplicados sem cliques na troca.
- Biblioteca de perfis com favoritos, prévia da curva, backup em `.zip` e associação automática ao dispositivo (mesmo trocando de porta USB).
- **Comparação A/B** entre dois perfis com nivelamento por estimativa ou por medição em LUFS de um trecho da música. Alterne por clique ou atalho global.

**Quick Configs**
- Salve o estado inteiro (saídas, volumes, EQ, roteamento dos apps) como uma cena e restaure com um clique ou atalho.

**Barra de menus**
- Medidor de nível e porcentagem de volume ao lado do ícone (opcional).
- Rolagem no ícone ajusta o volume; Option-clique silencia.
- Clique direito abre um menu rápido com dispositivo, perfis de EQ, A/B e Quick Configs.
- Fixe o popup para ele continuar aberto sobre as outras janelas.

## Instalação

Ainda não há versão compilada para download. Para compilar:

```bash
git clone https://github.com/karellima/ToneDesk.git
cd ToneDesk
xcodebuild build -project FineTune.xcodeproj -scheme FineTune \
  -configuration Release -destination 'platform=macOS'
```

Copie o `ToneDesk.app` gerado (em `DerivedData/…/Build/Products/Release/`) para `/Applications`.

### Permissões

Na primeira vez, o macOS pede:

| Permissão | Para quê |
|---|---|
| Gravação de áudio do sistema | Controlar o volume de cada app (obrigatória) |
| Microfone | Só para apps que usam dispositivos com entrada |
| Bluetooth | Conectar dispositivos pareados pelo menu |
| Acessibilidade | Teclas de mídia e atalhos globais (opcional) |

## Primeiros passos

1. Clique no ícone da barra de menus e ajuste o volume de cada app.
2. Para corrigir um fone: **Settings › Profiles › Import…** e escolha o `.txt` do [AutoEQ](https://autoeq.app) ou do REW. Veja o [guia de AutoEQ](guide/autoeq.md).
3. Para nivelar faixas num app específico (ex.: Qobuz): clique no botão de sliders na linha do app, ative **Track Leveler** e escolha o alvo (`-18`, `-16` ou `-14 LUFS`).
4. Para comparar dois perfis: escolha A e B em **Settings › Profiles** e clique no lado que quer ouvir. **Level-match** começa com uma estimativa por ruído rosa. Para medir a música, toque um trecho representativo na saída padrão e clique em **Measure 3 s**. O ToneDesk usa o app com maior sinal entre os ativos e não silenciados nessa saída, que precisa estar em estéreo, processa o mesmo trecho com cada perfil e atenua o mais alto. A medição fica em memória durante a sessão. Clique em **Use estimate** para voltar à estimativa.
5. Para salvar uma cena: no popup, crie uma Quick Config pelo cabeçalho.

## Automação

Controle o ToneDesk por URL, em scripts ou atalhos:

```bash
open "tonedesk://set-volumes?app=com.spotify.client&volume=50"
open "tonedesk://toggle-mute?app=com.hnc.Discord"
open "tonedesk://set-leveler?app=com.qobuz.desktop&enabled=true&target=-16"
```

Todos os comandos estão em [guide/url-schemes.md](guide/url-schemes.md). Problemas comuns: [guide/troubleshooting.md](guide/troubleshooting.md).

## Dados

Tudo fica em `~/Library/Application Support/ToneDesk/`:
- `settings.json` — configurações
- `AutoEQ/` — perfis importados

Para começar do zero, feche o app e apague a pasta.

## Desenvolvimento

```bash
xcodebuild test -project FineTune.xcodeproj -scheme FineTune \
  -destination 'platform=macOS' -only-testing:FineTuneTests
```

O projeto e o scheme mantêm o nome `FineTune` para facilitar a sincronização com o upstream. Regras de código e de áudio em tempo real: [CONTRIBUTING.md](CONTRIBUTING.md).

<details>
<summary>O que muda em relação ao FineTune</summary>

- Identidade própria: `com.karel.ToneDesk`, esquema `tonedesk://`, dados em pasta separada.
- EQ paramétrico por dispositivo com gráfico interativo.
- Perfis com até 64 filtros, biblioteca, backup e comparação A/B com nivelamento.
- Quick Configs.
- Balanço, mono, inversão L⇄R e limite de volume.
- Nivelador por faixa e por app (ITU-R BS.1770-4 com gating, travamento de ganho, modo álbum natural em *gapless* e *limiter* True-Peak com *lookahead*).
- Medidor de nível, rolagem e menu de clique direito na barra de menus; popup fixável.
- Modo "Bluetooth Output Only", que evita o perfil de chamada de baixa qualidade.
- Sem atualização automática (Sparkle) nem links de doação.

</details>

## Créditos e licença

Baseado no [FineTune](https://github.com/ronitsingh10/FineTune), de Ronit Singh. Mantido por Karel Cristian.
Distribuído sob a [GNU GPL v3.0](LICENSE), a mesma licença do projeto original.
