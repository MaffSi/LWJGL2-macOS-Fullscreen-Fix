# LWJGL 2.9.4 macOS Fullscreen Fix (Patch Dinâmico)

Patch dinâmico em Objective-C (`.dylib` injetada via `DYLD_INSERT_LIBRARIES`) para corrigir a tela cheia (`F11`) de jogos Java antigos baseados em **LWJGL 2.9.4** (como **Minecraft 1.2.5 / 1.4.7 / 1.5.2 / 1.6.4 / 1.7.10**) rodando em versões modernas do **macOS** (10.14 Mojave até macOS 26.x).

---

## 1. Motivação e Problema Original

Ao rodar Minecraft antigo (ex.: **Minecraft 1.2.5** no **MultiMC** com `lwjgl-2.9.4-nightly-20150209` e Oracle Java 8 x86_64 no **macOS 26.7.3**), pressionar **`F11`** para entrar em tela cheia falhava consistentemente:

- A tela ficava **completamente preta** ou **completamente branca**.
- Dentro de um mundo carregado, o fullscreen praticamente nunca funcionava.
- Na tela inicial, só funcionava ocasionalmente depois de apertar `F11` várias vezes seguidas (sintoma clássico de *race condition*).

### Causa raiz no código nativo da LWJGL 2.9.4

Analisando os fontes nativos da LWJGL 2 (`src/native/macosx/org_lwjgl_opengl_Display.m` e `src/native/macosx/org_lwjgl_opengl_MacOSXContextImplementation.m`), existem dois bugs principais no macOS moderno:

1. **API de tela cheia obsoleta (`enterFullScreenMode:withOptions:`):**
   - Em `+[MacOSXKeyableWindow createWindow]`, quando `window_info->fullscreen == true`, a LWJGL 2 chama:
     ```objc
     [window_info->view enterFullScreenMode:[NSScreen mainScreen] withOptions:nil];
     window_info->window = [window_info->view window];
     ```
   - `-[NSView enterFullScreenMode:withOptions:]` é uma API legada do OS X 10.5. No macOS moderno (10.14+), onde janelas são *layer-backed* (CoreAnimation), essa API combinada com `kCGLCPSurfaceBackingSize` e `setWantsBestResolutionOpenGLSurface:YES` quebra a superfície OpenGL, deixando a janela preta (`drawRect:`) ou branca (backing store vazio).

2. **Operações do `NSOpenGLContext` fora da *main thread*:**
   - Em `org_lwjgl_opengl_MacOSXContextImplementation.m`, os métodos `setView:`, `update` e `clearDrawable` do `NSOpenGLContext` são chamados diretamente da thread de renderização do Minecraft, e não da *main thread* do AppKit.
   - No macOS moderno, anexar/atualizar uma `NSView` no `NSOpenGLContext` fora da *main thread* gera *race condition* com o CoreAnimation e o ciclo de layout da janela — explicando por que só funcionava "na sorte" no menu inicial.

---

## 2. Como o Patch Funciona (Arquitetura Técnica)

Em vez de recompilar a LWJGL 2 inteira do zero (que exigiria `ant` + JDK completo para gerar todos os bindings C do OpenGL), o patch usa **Objective-C Method Swizzling** em tempo de execução, sem depender de offsets privados de structs da `liblwjgl.dylib`:

### Arquivos desta pasta

- **`lwjgl2_macos_fix.m`**: código-fonte em Objective-C (compilado com `-fno-objc-arc`).
- **`lwjgl2_macos_fix.dylib`**: biblioteca dinâmica compilada (`x86_64`) e assinada ad-hoc (`codesign -f -s -`).
- **`wrapper.sh`**: script portátil para usar no campo *Wrapper command* do MultiMC/PrismLauncher.
- **`README.md`**: este documento.

### Hooks aplicados no construtor (`__attribute__((constructor))`)

1. **`NSOpenGLContext` (`setView:`, `update`, `clearDrawable`)**
   - Todos passam por `LWJGLFixMainRunner`, que usa `performSelectorOnMainThread:withObject:waitUntilDone:YES modes:@[NSRunLoopCommonModes]]` quando chamado fora da *main thread*.
   - Usar `NSRunLoopCommonModes` (em vez de `dispatch_sync(dispatch_get_main_queue(), ...)`) evita travamentos durante *live resize* e loops modais do AppKit.
   - Em `setView:`, quando `view != nil`, também chama `update` imediatamente na *main thread* para garantir o *drawable* válido antes do primeiro frame.

2. **`NSView` (`enterFullScreenMode:withOptions:`, `exitFullScreenModeWithOptions:`, `isInFullScreenMode`)**
   - Os swizzles são instalados diretamente na classe `NSView` (já carregada no momento do construtor, evitando qualquer corrida com o `dlopen` posterior da `liblwjgl.dylib`), mas filtram **estritamente** objetos cuja classe seja `"MacOSXOpenGLView"`. Qualquer outra `NSView` chama a implementação original.
   - **Ao entrar em fullscreen (`enterFullScreenMode:withOptions:`):**
     - Desativa `wantsBestResolutionOpenGLSurface` e, quando a resolução solicitada coincide com o tamanho do `NSScreen` em pontos, desativa `kCGLCESurfaceBackingSize` (evitando tela em 1/4 em Retina e bugs de superfície no macOS moderno).
     - Aplica `[NSApp setPresentationOptions:NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar]` **antes** de criar a janela (para o AppKit não restringir a janela abaixo da Menu Bar).
     - Cria uma janela **borderless fullscreen** (`NSWindowStyleMaskBorderless`, `NSNormalWindowLevel`) usando a própria classe `MacOSXKeyableWindow` da LWJGL 2 cobrindo `[targetScreen frame]`, anexa a `MacOSXOpenGLView` como `contentView` e `delegate`, foca a janela e chama `setView:` + `update` no `NSOpenGLContext`.
     - Como `+[MacOSXKeyableWindow createWindow]` faz `window_info->window = [window_info->view window]` logo em seguida, a LWJGL 2 recebe automaticamente nossa janela borderless sem precisar mexer em nenhum offset de memória privado.
     - Como o nível da janela é `NSNormalWindowLevel`, `Cmd+Tab` continua funcionando normalmente (ao trocar de app, Dock e Menu Bar reaparecem; ao voltar para o jogo, somem de novo).
   - **Ao sair do fullscreen (`exitFullScreenModeWithOptions:`):**
     - Restaura `NSApplicationPresentationDefault`, remove o `delegate`, destaca a view, fecha e libera a janela borderless com segurança.

3. **`MacOSXKeyableWindow` (patch aplicado sob demanda na primeira entrada em fullscreen)**
   - Adiciona `canBecomeMainWindow` retornando `YES`.
   - Sobrescreve `constrainFrameRect:toScreen:` para não recortar os 24px da barra de menu na janela fullscreen (`g_fsWindow`).
   - Sobrescreve `setCollectionBehavior:` para remover `NSWindowCollectionBehaviorFullScreenPrimary` (`1 << 7`) da janela borderless `g_fsWindow`, evitando conflito com o fullscreen nativo de Spaces do macOS.

---

## 3. Como Usar no MultiMC (ou PrismLauncher)

### Passo a passo

1. Copie `lwjgl2_macos_fix.dylib` e `wrapper.sh` para uma pasta (pode usar esta própria pasta ou uma subpasta dentro da instância).
2. Garanta permissão de execução no script:
   ```bash
   chmod +x /caminho/para/wrapper.sh
   ```
3. No **MultiMC**, abra **Editar Instância → Configurações → Comandos Personalizados**:
   - Marque **Comandos personalizados** (`OverrideCommands=true`).
   - Em **Comando wrapper** (`WrapperCommand`), coloque:
     ```text
     /bin/sh "/Users/mateus.sousa/Desktop/LWJGL2-macOS-Fullscreen-Fix/wrapper.sh"
     ```
     *(Ajuste o caminho se mover a pasta. Usar `/bin/sh "..."` evita problemas com espaços no caminho e com o SIP do macOS, pois o `DYLD_INSERT_LIBRARIES` só é exportado dentro do script logo antes do `exec "$@"` para o binário `java`.)*
4. **Feche e reabra o MultiMC** se tiver editado o `instance.cfg` manualmente no disco (o MultiMC mantém o `instance.cfg` em memória enquanto aberto).
5. Ao iniciar o jogo, confirme no console do MultiMC que aparece a linha:
   ```text
   [LWJGL2-macOS-Fix] Patch ativo (borderless fullscreen + NSOpenGLContext main-thread sync)
   ```

---

## 4. Como Recompilar (para futuras modificações / outras IAs)

Requer apenas o Apple Command Line Tools (`clang` + macOS SDK).

```bash
clang -shared -fPIC -fno-objc-arc -O2 -Wall -Wno-deprecated-declarations \
  -framework Cocoa -framework OpenGL \
  lwjgl2_macos_fix.m -o lwjgl2_macos_fix.dylib

codesign -f -s - lwjgl2_macos_fix.dylib
```

Para testar rapidamente se a injeção funciona no binário Java da máquina:

```bash
./wrapper.sh "/Library/Internet Plug-Ins/JavaAppletPlugin.plugin/Contents/Home/bin/java" -version
```

Deve imprimir `[LWJGL2-macOS-Fix] Patch ativo (...)` antes da versão do Java.

---

## 5. Requisitos e Observações Importantes

- **Arquitetura:** O binário `.dylib` atual foi compilado para **`x86_64`** (Intel / Rosetta 2). Se for usar com um Java nativo **Apple Silicon (`arm64`)**, basta recompilar com o comando da seção 4 (ou gerar universal com `-arch x86_64 -arch arm64`).
- **Hardened Runtime / Entitlements do Java:** A injeção via `DYLD_INSERT_LIBRARIES` exige que o binário `java` tenha os entitlements `com.apple.security.cs.allow-dyld-environment-variables` e `com.apple.security.cs.disable-library-validation` (o Oracle Java 8 `1.8.0_513` possui ambos). Caso alguma JVM futura bloqueie `DYLD_INSERT_LIBRARIES`, a alternativa limpa é aplicar exatamente a mesma lógica diretamente em `org_lwjgl_opengl_Display.m` e `org_lwjgl_opengl_MacOSXContextImplementation.m` e recompilar a própria `liblwjgl.dylib` da LWJGL 2.9.4.
- **Não misturar com o botão verde nativo do macOS:** Use `F11` para alternar tela cheia. Se quiser desativar o botão verde de Spaces da janela, adicione `-Dorg.lwjgl.opengl.Display.disableOSXFullscreenModeAPI=true` nos argumentos da JVM.
