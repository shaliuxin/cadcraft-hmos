import native from 'libcadcraft.so';
import { common } from '@kit.AbilityKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { i18n } from '@kit.LocalizationKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { display } from '@kit.ArkUI';
import { inputMethod } from '@kit.IMEKit';
import hilog from '@ohos.hilog';
import { SYSTEM_THEME_DARK, SYSTEM_THEME_LIGHT } from '../SystemTheme';

// Mirrors the Rust `Config` deserialized in native/rust/src/lib.rs.
class NativeConfig {
  files: string;
  documents: string;
  scale: number;
  language: string;
  systemLocale: string;
  displayP3: boolean;
  systemTheme: string;
  fullscreen: boolean;
  deviceType: string;
  widthVp: number;
  constructor(files: string, documents: string, scale: number, language: string, systemLocale: string,
              displayP3: boolean, systemTheme: string, fullscreen: boolean, deviceType: string, widthVp: number) {
    this.files = files;
    this.documents = documents;
    this.scale = scale;
    this.language = language;
    this.systemLocale = systemLocale;
    this.displayP3 = displayP3;
    this.systemTheme = systemTheme;
    this.fullscreen = fullscreen;
    this.deviceType = deviceType;
    this.widthVp = widthVp;
  }
}

/**
 * 系统语言的完整 BCP-47 标签（如 `zh-Hans-CN`）：Rust 侧用它决定界面语言，也据此挑中文字体。
 * getSystemLocale 在个别设备上可能不可用，退回只带语言的 getSystemLanguage。
 */
function systemLocaleTag(): string {
  try {
    const locale = i18n.System.getSystemLocale();
    if (locale && locale.length > 0) {
      return locale;
    }
  } catch (error) {
    console.info(`System locale unavailable: ${(error as Error).message}`);
  }
  return i18n.System.getSystemLanguage();
}

class NativeMessage { kind: string = ''; text: string = ''; }

@Entry
@Component
struct Index {
  @State private failure: string = '';
  @State private initialized: boolean = false;
  @State private startupVisible: boolean = true;
  @State private startupOpacity: number = 1;
  private alive: boolean = false;
  private generation: number = 0;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  @State private deviceScale: number = 1;
  // 中文输入法（官方「自定义编辑框」方案，与 DeckCraft/WordCraft/GridCraft/SolidCraft 同一修法）：
  // attach 前必须先有一个获焦的 ArkUI 编辑组件（XComponent 原生表面不算），
  // 且监听器必须在 attach 成功之后注册（提前注册抛 12800009，键盘完全不弹）。
  private imeController: inputMethod.InputMethodController | undefined = undefined;
  private imeAttached: boolean = false;
  private imeShown: boolean = false;
  // 软键盘面板真实显隐（sendKeyboardStatus SHOW/HIDE）。硬件字符键转发判据用它而非
  // imeShown：attach 成功即置 imeShown=true 与面板是否真弹出无关（桌面形态常态不弹）。
  private imePanelShown: boolean = false;
  private imeInComposition: boolean = false;
  // 系统侧软键盘被抢自愈计数：系统对话框等抢焦点时 inputmethod_service 会 RemoveClientInfo
  // 移除本应用 client，此后软键盘提交全部落空；egui 焦点不变 => Rust 不再发 'ime show'
  // => 永不重 attach。判据：应用主动收起会先置 imeWanted=false，故 HIDE 且 imeWanted=true
  // 必为系统侧被抢 => scheduleImeHeal 重走 attach 链；连续 4 次封顶防焦点震荡循环。
  private imeHealTries: number = 0;
  private imeHealPending: boolean = false;
  // 硬件键盘修饰键状态（总纲 §68）：IME 锚点/画布持焦期间 onKeyEvent 会截获
  // 硬件事件；修饰键自身也被截获，需自行跟踪（getModifierKeyState 部分 SDK 不可用）。
  private keyCtrl: boolean = false;
  private keyShift: boolean = false;
  private keyAlt: boolean = false;
  private imeBound: boolean = false;
  private imeWanted: boolean = false;
  // 文件 picker 打开期间：锚点失焦自愈的聚焦请求必须跳过（否则把前台抢回本窗口）。
  private picking: boolean = false;
  // #78：系统会把已确认上屏文本直接写进持焦锚点 TextInput 组件（组件级 onChange）。
  // controller 监听器是否收到不可靠（client 可能被系统移除），onChange 是系统自己的
  // 提交通道、不可绕过：跟踪锚点值长度，增量转 commit、减量转 delete。
  private anchorLen: number = 0;
  // insertText 监听器去重窗口：同一提交若 300ms 内既走监听器又走 onChange，只转发一次。
  private lastInsertTs: number = 0;
  private lastInsertText: string = '';
  // #78 双通道去重：onKeyEvent 硬件转发与 onChange 组件捕获会对同一字符各触发一次
  // （真机实证 aabbcc 双份上屏）。以「最近一次转发」为锚，300ms 内同值/同长度删除
  // 的第二次触发直接丢弃，保证每字符恰好上屏一次。
  private recentFwdTs: number = 0;
  private recentFwdText: string = '';
  private recentDelTs: number = 0;
  private recentDelLen: number = -1;
  // #78 重复上屏加固：字符串去重在「单字符已转发、多字符增量再来」时会漏（s、k 已逐个
  // 转发后，锚点 onChange 增量 sk 又被转发一次，屏幕上出现重复字符，真机日志实证）。
  // 改为计数：记录锚点上次 onChange 基线以来已由 onKeyEvent/insertText 转发的字符数，
  // 若该数已覆盖锚点新增字符数，说明这批字符已转发过，直接丢弃。
  private fwdSinceBase: number = 0;
  aboutToAppear(): void {
    console.info('CADCraft native page appearing');
    this.imeDiag('page aboutToAppear');
    this.alive = true;
    this.generation++;
    this.initializeHost(this.generation);
    // 启动兜底：遮罩盖在 XComponent 之上，若首帧通知因任何原因没到，它会永久遮住原生画面
    // （表现为满屏漆黑）。到点必须揭开。
    setTimeout((): void => { this.hideStartup(); }, 4000);
    // #78 最终焦点策略（2026-12-20 真机验证通过）：系统按「是否有编辑组件持焦」决定
    // 软键盘中/英模式。锚点 TextInput 用 .defaultFocus(true) 持焦（框架级保证，无
    // onLoad 时机竞态）。周期抢焦与启动 attach 均已移除——焦点操纵会干扰系统 IME
    // 会话建立（中文打不出）。
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.generation++;
    this.initialized = false;
    native.active(false);
  }

  // 总纲 §49：系统返回键与 × 走同一关窗守卫链——native.close() → Message::Close →
  // 注入 ViewportEvent::Close → Rust close_path 校验未保存文档（有则弹「是否保存」
  // 并暂缓，无则 Confirm → notify close → terminateSelf）。不拦截则系统默认行为
  // 直接销毁 ability，未保存数据静默丢失。
  onBackPress(): boolean {
    if (!this.alive) {
      return false;
    }
    try {
      native.close();
    } catch (error) {
      console.warn(`CADCraft back close failed: ${(error as Error).message}`);
      return false;
    }
    return true;
  }

  private async initializeHost(generation: number): Promise<void> {
    try {
      let scale: number = this.getUIContext().vp2px(1);
      this.deviceScale = scale;
      let systemTheme = AppStorage.get<string>('cadcraftSystemTheme') ?? '';
      if (systemTheme !== SYSTEM_THEME_DARK && systemTheme !== SYSTEM_THEME_LIGHT) {
        systemTheme = '';
      }
      const filesDir = this.context.filesDir;
      const documents = filesDir + '/Documents';
      try { fileIo.mkdirSync(documents, true); } catch (e) { /* exists */ }
      native.init(JSON.stringify(new NativeConfig(
          filesDir, documents, scale, i18n.System.getSystemLanguage(), systemLocaleTag(), false, systemTheme,
          false, deviceInfo.deviceType, this.getUIContext().px2vp(display.getDefaultDisplaySync().width))),
        (id: number, message: string, data: ArrayBuffer): void => { this.receive(id, message, data); });
      this.initialized = true;
      this.failure = '';
      // A file launched from the system shares its URI through onNewWant.
      const want = AppStorage.get<string>('cadcraftOpenWant');
      if (want && want.length > 0) {
        AppStorage.setOrCreate('cadcraftOpenWant', '');
        this.openWant(want);
      }
    } catch (error) {
      if (this.alive && generation === this.generation) { this.failure = (error as Error).message; }
    }
  }

  private openWant(uri: string): void {
    try {
      const path = new fileUri.FileUri(uri).path;
      const name = path.length > 0 ? path.substring(path.lastIndexOf('/') + 1) : 'document';
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const bytes = this.readAll(file.fd);
      fileIo.closeSync(file);
      native.open(name, bytes);
    } catch (error) {
      console.error(`CADCraft open want failed: ${(error as Error).message}`);
    }
  }

  private readAll(fd: number): ArrayBuffer {
    const chunks: ArrayBuffer[] = [];
    let total = 0;
    const bufSize = 1024 * 1024;
    while (true) {
      const buf = new ArrayBuffer(bufSize);
      const n = fileIo.readSync(fd, buf);
      if (n <= 0) { break; }
      chunks.push(n === bufSize ? buf : buf.slice(0, n));
      total += n;
    }
    const out = new Uint8Array(total);
    let offset = 0;
    for (const c of chunks) {
      out.set(new Uint8Array(c), offset);
      offset += c.byteLength;
    }
    return out.buffer;
  }

  /**
   * 把 picker 授权的 `src`（完整 URI 或裸路径）落盘到沙箱 `dst`。
   * 用 openSync(URI) 打开再读取，而不是 copyFileSync：picker 授予的是「URI 级权限」，
   * 对网络/外部挂载盘（file://docs/storage/userExternal/<IP>/...）这类 URI，copyFileSync
   * 走裸路径解析会失败（"No such file or directory" / errno 107），而 openSync 按授权 URI 读能成功。
   * 成功返回 true，失败返回 false（调用方继续尝试其它来源）。
   */
  private copyViaOpenSync(src: string, dst: string): boolean {
    try {
      const file = fileIo.openSync(src, fileIo.OpenMode.READ_ONLY);
      try {
        const data = this.readAll(file.fd);
        const out = fileIo.openSync(dst, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
        try {
          fileIo.writeSync(out.fd, data);
        } finally {
          fileIo.closeSync(out);
        }
        return true;
      } finally {
        fileIo.closeSync(file);
      }
    } catch (e) {
      console.warn(`CADCraft pick open: openSync(${src}) failed (${(e as Error).message})`);
      return false;
    }
  }

  private receive(id: number, message: string, data: ArrayBuffer): void {
    const request = JSON.parse(message) as NativeMessage;
    console.info(`CADCraft native ${request.kind}: ${request.text}`);
    if (!this.alive) {
      if (id > 0) { native.reply(id, false, 'cancelled', new ArrayBuffer(0)); }
      return;
    }
    if (request.kind === 'error') {
      this.failure = request.text;
    } else if (request.kind === 'ready' || request.kind === 'first_frame') {
      this.failure = '';
      if (request.kind === 'first_frame') { this.revealEditor(); }
    } else if (request.kind === 'close') {
      this.context.terminateSelf();
    } else if (request.kind === 'url') {
      this.context.startAbility({ action: 'ohos.want.action.viewData', uri: request.text })
        .catch((error: BusinessError) => { console.error(`External link: ${error.message}`); });
    } else if (request.kind === 'open' || request.kind === 'file') {
      this.pickDocument(id, false);
    } else if (request.kind === 'save') {
      this.pickSave(id, request.text);
    } else if (request.kind === 'ime') {
      // Rust 通知：egui 文本字段获得/失去焦点 → 弹起/收起软键盘。
      this.setImeKeyboard(request.text === 'show');
    }
  }

  // ===================== 中文输入法（IME） =====================
  // 鸿蒙软键盘中文输入法走 InputMethod 框架，不经 XComponent 原始按键事件。
  // 顺序（真机实测，不可颠倒）：锚点获焦 → attach(true) → **attach 成功后**注册监听。

  private imeControllerOrGet(): inputMethod.InputMethodController | undefined {
    if (this.imeController) {
      return this.imeController;
    }
    try {
      const controller: inputMethod.InputMethodController = inputMethod.getController();
      this.imeController = controller;
      return controller;
    } catch (error) {
      console.error(`CADCraft IME controller failed: ${(error as Error).message}`);
      return undefined;
    }
  }

  private bindImeListeners(controller: inputMethod.InputMethodController): void {
    if (this.imeBound) {
      return;
    }
    try {
      // insertText = 已确认上屏文本；setPreviewText = 拼音组合态；finishTextPreview = 组合结束；
      // deleteLeft = 退格（组合态内由键盘自行处理）；sendFunctionKey = 回车；sendKeyboardStatus = 显隐。
      controller.on('insertText', (text: string): void => {
        // 总纲 §68 模式 B：提交即复位组合态标志，否则标志卡 true、后续 deleteLeft
        // 被永久抑制（搜索框输入后退格失效的根因之一）。
        this.imeInComposition = false;
        this.imeHealTries = 0;
        this.lastInsertTs = Date.now();
        this.lastInsertText = text;
        console.info(`CADCraft IME insertText commit len=${text.length}`);
        this.imeDiag(`insertText len=${text.length} text=${text}`);
        // 去重：300ms 内同值已由 onKeyEvent 转发过则丢弃（防双上屏）。
        if ((Date.now() - this.recentFwdTs) < 300 && this.recentFwdText === text) {
          this.imeDiag('insertText skipped (dup)');
          return;
        }
        this.fwdCommit(text);
        this.fwdSinceBase += text.length;
      });
      controller.on('setPreviewText', (text: string, _range: inputMethod.Range): void => {
        this.imeInComposition = (text.length > 0);
        this.imeDiag(`preview ${text}`);
        this.sendIme('preedit', text);
      });
      controller.on('finishTextPreview', (): void => { this.imeInComposition = false; this.sendIme('preedit', ''); });
      controller.on('deleteLeft', (length: number): void => {
        this.imeDiag(`deleteLeft ${length}`);
        if (!this.imeInComposition) {
          // 去重：300ms 内同长度删除已由 onKeyEvent/onChange 转发过则丢弃。
          if ((Date.now() - this.recentDelTs) < 300 && this.recentDelLen === length) {
            this.imeDiag('deleteLeft skipped (dup)');
            return;
          }
          this.fwdDelete(length);
        }
      });
      controller.on('sendFunctionKey', (_key: inputMethod.FunctionKey): void => { this.imeDiag('functionKey'); this.sendIme('enter', ''); });
      controller.on('sendKeyboardStatus', (status: inputMethod.KeyboardStatus): void => {
        this.imeShown = (status === inputMethod.KeyboardStatus.SHOW);
        this.imePanelShown = (status === inputMethod.KeyboardStatus.SHOW);
        this.imeDiag(`keyboardStatus ${status}`);
        // 系统侧被抢自愈：HIDE 且应用仍想要键盘 => 系统把 client 移除/键盘强收 => 重 attach。
        if (!this.imeShown && this.imeWanted) {
          this.scheduleImeHeal();
        }
      });
      this.imeBound = true;
      console.info('CADCraft IME listeners bound');
      this.imeDiag('listeners bound');
    } catch (error) {
      console.warn(`CADCraft IME bind failed: ${(error as Error).message}`);
      this.imeDiag(`bind failed ${(error as Error).message}`);
    }
  }

  private async setImeKeyboard(show: boolean): Promise<void> {
    if (!this.alive) {
      return;
    }
    this.imeWanted = show;
    const controller = this.imeControllerOrGet();
    if (!controller) {
      return;
    }
    if (show) {
      try {
        this.getUIContext().getFocusController().requestFocus('cadcraft-ime-anchor');
      } catch (error) {
        console.warn(`CADCraft IME anchor focus failed: ${(error as Error).message}`);
      }
      try {
        await controller.attach(true, this.imeTextConfig());
        this.imeAttached = true;
        this.imeShown = true;
        console.info('CADCraft IME attached');
        this.imeDiag('setImeKeyboard attach ok');
      } catch (error) {
        console.warn(`CADCraft IME attach failed: ${(error as Error).message}`);
        this.imeDiag(`setImeKeyboard attach failed ${(error as Error).message}`);
        try {
          await controller.showTextInput(inputMethod.RequestKeyboardReason.OTHER);
          this.imeAttached = true;
          this.imeShown = true;
        } catch (e2) {
          console.warn(`CADCraft IME show failed: ${(e2 as Error).message}`);
        }
      }
      if (this.imeAttached) {
        this.bindImeListeners(controller);
        try {
          // PC 模式/外接键盘下 attach(true) 可能只出现悬浮工具栏，TOUCH 理由尝试强制展开面板。
          await controller.showTextInput(inputMethod.RequestKeyboardReason.TOUCH);
        } catch (error) {
          console.warn(`CADCraft IME touch-show failed: ${(error as Error).message}`);
        }
      }
    } else {
      this.imeInComposition = false;
      try {
        if (this.imeAttached) { await controller.hideTextInput(); }
      } catch (error) {
        console.warn(`CADCraft IME hide failed: ${(error as Error).message}`);
      }
      try {
        if (this.imeAttached) { await controller.detach(); }
      } catch (error) {
        // 未绑定 / 重复 detach：忽略。
      }
      this.imeAttached = false;
      this.imeShown = false;
      this.imePanelShown = false;
      this.imeDiag('setImeKeyboard hide');
    }
  }

  // 系统侧软键盘被抢后自愈：重走「锚点获焦 → attach → 弹面板」链。仅由
  // sendKeyboardStatus=HIDE 且 imeWanted=true 触发（应用主动收起不会命中该判据）；
  // 连续 4 次封顶防焦点震荡循环，用户真实上屏（insertText）时计数归零。
  private scheduleImeHeal(): void {
    if (this.imeHealTries >= 4 || this.imeHealPending || !this.alive) {
      return;
    }
    this.imeHealPending = true;
    this.imeHealTries++;
    setTimeout(() => {
      this.imeHealPending = false;
      console.warn(`CADCraft IME heal: keyboard hidden by system while wanted, re-attach (try ${this.imeHealTries})`);
      this.setImeKeyboard(true);
    }, 250);
  }

  // OHOS keycode → 字符：字母 A-Z=2017-2042 连续、数字 0-9=2000-2009 连续、空格=2050。
  // 大小写由 this.keyShift 决定（shift 键事件先于字符键到达 onKeyEvent）。
  private hwKeyChar(keyCode: number): string {
    if (keyCode >= 2017 && keyCode <= 2042) {
      const c: string = String.fromCharCode(keyCode - 2017 + 97);
      return this.keyShift ? c.toUpperCase() : c;
    }
    if (keyCode >= 2000 && keyCode <= 2009) { return String.fromCharCode(keyCode); }
    if (keyCode === 2050) { return ' '; }
    return '';
  }

  private imeTextConfig(): inputMethod.TextConfig {
    return {
      inputAttribute: {
        textInputType: inputMethod.TextInputType.TEXT,
        enterKeyType: inputMethod.EnterKeyType.NEWLINE,
        consumeKeyEvents: true,
      },
    };
  }

  private sendIme(op: string, text: string): void {
    if (!this.alive) {
      return;
    }
    this.imeDiag(`sendIme ${op} ${text}`);
    native.input(JSON.stringify({ kind: 'ime', op, text }));
  }

  // 转发 commit 并记录去重锚（300ms 内同值触发视为同一字符的第二次通道）。
  private fwdCommit(text: string): void {
    this.recentFwdTs = Date.now();
    this.recentFwdText = text;
    this.sendIme('commit', text);
  }

  // 转发 delete 并记录去重锚。
  private fwdDelete(length: number): void {
    this.recentDelTs = Date.now();
    this.recentDelLen = length;
    this.sendIme('delete', String(length));
  }

  // #78 排查诊断通道：真机实测 hilog 不收应用 console.*（0 条），关键行改写沙箱
  // 文件，hdc 拉回分析。Rust 侧写同一文件（lib.rs ime_diag），两侧时间戳对齐定位断点。
  private imeDiag(line: string): void {
    // 双通道：hilog 实时可拉（上一会话只验证过 console.* 不进 hilog，直调 hilog 未验证），
    // 沙箱文件持久可回看。任一通道成功即完成观测，互不阻塞主链。
    try {
      hilog.info(0x0000, 'CADCraftIME', '%{public}s', `[${Date.now()}] ${line}`);
    } catch (error) { /* hilog 不可用不影响文件通道 */ }
    try {
      const path: string = this.context.filesDir + '/ime_diag.log';
      const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.APPEND);
      fileIo.writeSync(file.fd, `[${Date.now()}] ${line}\n`);
      fileIo.closeSync(file);
    } catch (error) { /* 诊断不得影响主链 */ }
  }

  // 锚点 TextInput 组件级 onChange：系统提交通道的兜底捕获。增量=commit、减量=delete；
  // 与 insertText 监听器 300ms 去重，防双输入。
  private anchorTextChanged(text: string): void {
    this.imeDiag(`anchor onChange len=${text.length}`);
    if (text.length > this.anchorLen) {
      const delta: string = text.substring(this.anchorLen);
      const n: number = text.length - this.anchorLen;
      // 计数去重：锚点是已转发输入的镜像。若自锚点上次 onChange 基线以来已由
      // onKeyEvent/insertText 转发了至少 n 个字符，这批 delta 字符已转发过 → 丢弃。
      const dup: boolean = this.fwdSinceBase >= n;
      if (dup) {
        this.imeDiag('anchor commit skipped (dup)');
      } else {
        this.imeDiag(`anchor commit delta=${JSON.stringify(delta)}`);
        this.fwdCommit(delta);
      }
    } else if (text.length < this.anchorLen) {
      const n: number = this.anchorLen - text.length;
      // #78：只对 key 事件路径哨兵去重（recentDelLen<0 = onKeyEvent 已以 key 事件
      // 转发退格）。不再对 fwdDelete 设的正长度哨兵去重——否则连续软键盘退格（间隔
      // <300ms）的后续删除会被误吞（真机实证：用户 146-177ms 连按 3 次只首次生效）。
      // deleteLeft 监听器本机无触发实证；若日后引发双删再单独处理。
      const dup: boolean = (Date.now() - this.recentDelTs) < 300 && this.recentDelLen < 0;
      if (dup) {
        this.imeDiag('anchor delete skipped (dup)');
      } else {
        this.imeDiag(`anchor delete ${n}`);
        this.fwdDelete(n);
      }
    }
    this.fwdSinceBase = 0;
    this.anchorLen = text.length;
  }

  private async pickDocument(id: number, _gallery: boolean): Promise<void> {
    const generation = this.generation;
    try {
      this.picking = true;
      const uris = await new picker.DocumentViewPicker(this.context).select(new picker.DocumentSelectOptions());
      this.picking = false;
      if (!this.alive || generation !== this.generation || uris.length === 0) {
        console.info(`CADCraft pick open: cancelled (alive=${this.alive} gen ${generation}!=${this.generation} n=${uris.length})`);
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      const uriStr = uris[0];
      const info = new fileUri.FileUri(uriStr);
      const baseName = info.name || uriStr.substring(uriStr.lastIndexOf('/') + 1) || 'document';
      console.info(`CADCraft pick open: uri=${uriStr} path=${info.path} name=${baseName}`);

      // 把 picker 授权的文件落进沙箱 .inbox，Rust 侧再用 std::fs 按路径读取。
      // 注意：writeSync 的 buffer 参数必须是 ArrayBuffer/string，传 Uint8Array 视图会触发
      // "Invalid arraybuffer or options"（readAll 返回的就是 ArrayBuffer，符合要求）。
      const inbox = this.context.filesDir + '/.inbox';
      try {
        fileIo.mkdirSync(inbox, true);
      } catch (e) {
        // 目录已存在。
      }
      const dst = inbox + '/' + Date.now() + '_' + baseName;
      // 落盘顺序：先按 picker 完整 URI 的授权读（对网络/外部挂载盘 file://docs/... 也能读到），
      // 再按解码后的裸路径读，最后才退回 copyFileSync（兼容本地普通文件）。
      let via = '';
      if (uriStr.length > 0 && this.copyViaOpenSync(uriStr, dst)) {
        via = 'picker URI';
      } else if (info.path.length > 0 && this.copyViaOpenSync(info.path, dst)) {
        via = 'decoded path';
      } else {
        fileIo.copyFileSync(uriStr, dst);
        via = 'copyFileSync (fallback)';
      }
      const size = fileIo.statSync(dst).size;
      console.info(`CADCraft pick open: copied ${size} bytes -> ${dst} via ${via}`);
      // 把沙箱路径回传给 Rust（open/file 读此路径，save 写此路径）。
      native.reply(id, true, dst, new ArrayBuffer(0));
    } catch (error) {
      this.picking = false;
      const err = error as Error;
      console.error(`CADCraft pick open FAILED: ${err.message}\n${err.stack ?? ''}`);
      native.reply(id, false, String(err.message ?? error), new ArrayBuffer(0));
    }
  }

  // v1 limitation: the chosen name is written into the app sandbox (filesDir). True OS-level
  // "save to user location" needs a write-back request loop and is deferred.
  private async pickSave(id: number, suggested: string): Promise<void> {
    const generation = this.generation;
    try {
      const name = suggested.length > 0 ? suggested : 'drawing.dwg';
      if (!this.alive || generation !== this.generation) {
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      const path = this.context.filesDir + '/' + name;
      console.info(`CADCraft save (sandbox) -> ${path}`);
      native.reply(id, true, path, new ArrayBuffer(0));
    } catch (error) {
      native.reply(id, false, (error as Error).message, new ArrayBuffer(0));
    }
  }

  private hideStartup(): void {
    if (!this.alive || !this.startupVisible) { return; }
    this.startupOpacity = 0;
    this.startupVisible = false;
  }

  private revealEditor(): void {
    if (!this.startupVisible) { return; }
    // 遮罩必须无条件消失：动画在任何环节失败都不能把原生画面永久盖住。
    try {
      this.getUIContext().animateTo({ duration: 320, curve: Curve.EaseOut, onFinish: (): void => this.hideStartup() },
        (): void => { this.startupOpacity = 0; });
    } catch (error) {
      console.warn(`Reveal animation failed: ${(error as Error).message}`);
      this.hideStartup();
    }
    // 兜底：动画若被系统丢弃（回调线程/丢帧），首帧之后必须让原生画面露出来。
    setTimeout((): void => this.hideStartup(), 600);
  }

  build() {
    Stack() {
      if (this.initialized) {
        XComponent({ id: 'cadcraft-native', type: XComponentType.SURFACE, libraryname: 'cadcraft' })
          .width('100%').height('100%')
          .onLoad((): void => {
            // #78 中文输入焦点铁律（真机实证，2026-12-20）：输入法框架按「软键盘弹出时
            // 是否有编辑组件获焦」决定中/英模式。XComponent（非编辑组件）持焦时系统强制
            // 软键盘英文模式、切不到中文；锚点（TextInput 编辑组件）持焦时中文可用
            // （22:02 加固版实证：anchor onChange 通道上屏汉字）。故初始焦点必须给锚点，
            // 不能给 XComponent 本体（defaultFocus 已移除）。
            this.imeDiag('xcomponent onLoad');
            try { this.getUIContext().getFocusController().requestFocus('cadcraft-ime-anchor'); } catch (e) {}
          })
          // 不设 focusOnTouch：打字期间点击画布若把焦点抢回 XComponent（非编辑代理），
          // 会断开输入法绑定导致键盘收起；触摸/指针事件不经 ArkUI 焦点，不受影响。
          // 不设 defaultFocus：初始焦点由 onLoad 给 IME 锚点（见上），XComponent 不抢焦。
          .id('cadcraft-editor').focusable(true)
          .onKeyEvent((event: KeyEvent): boolean => {
            // 总纲 §68 模式 A/C：本组件持焦期间硬件键事件派发到此处。只拦截
            // Backspace(2055)/ForwardDel(2071) 并转发 native（native 已映射为
            // egui Key::Backspace/Delete）；字符键等其余按键保持系统原路径
            // （return false），避免双输入或改变既有行为。
          if (!this.alive) { return false; }
            let down: boolean = event.type === KeyType.Down;
            if (event.keyCode === 2072 || event.keyCode === 2073) { this.keyCtrl = down; }
            else if (event.keyCode === 2047 || event.keyCode === 2048) { this.keyShift = down; }
            else if (event.keyCode === 2045 || event.keyCode === 2046) { this.keyAlt = down; }
          if (event.keyCode === 2055 || event.keyCode === 2071) {
            // 退格/前删以 key 事件转发 native；系统同时会改锚点值（组件级写），
            // onChange 减量分支靠该哨兵去重（recentDelLen<0 = 窗口内任意长度匹配）。
            this.recentDelTs = Date.now();
            this.recentDelLen = -1;
            this.imeDiag(`xcomponent del key code=${event.keyCode} down=${down}`);
            native.input(JSON.stringify({
              kind: 'key', code: event.keyCode, action: down ? 0 : 1,
              ctrl: this.keyCtrl, shift: this.keyShift, alt: this.keyAlt, text: ''
            }));
            return true;
          }
          // 总纲 §78：字符键在 XComponent 持焦时同样转发（与锚点同款逻辑）；两组件
          // 只有一者持焦，不会重复输入。
            if (down && !this.imePanelShown) {
              let ch: string = this.hwKeyChar(event.keyCode);
              if (ch.length === 0) { const kt: string = event.keyText; if (kt.length === 1 && kt.charCodeAt(0) >= 32) { ch = kt; } }
              if (ch.length > 0) { this.imeDiag(`xcomponent onKeyEvent hw commit code=${event.keyCode}`); this.fwdCommit(ch); this.fwdSinceBase += ch.length; return true; }
            }
            return false;
          })
      }
      // 隐藏的 IME 锚点：输入法框架只认「获得焦点的编辑组件」为可输入位置，
      // attach 前必须先聚焦它（官方自定义编辑框方案）。
      // 必须是 TextInput（可编辑组件）而非 Text：框架按「获焦节点是否编辑组件」
      // 决定 needKB——桌面形态下 Text 锚点被判 notNeedKB，软键盘面板永不自动弹出
      // （用户实测「输入不了中文」根因：面板不弹 => 无法切换中文输入法）。
      TextInput({ text: '' })
        .id('cadcraft-ime-anchor')
        .focusable(true)
        // #78：锚点必须自页面加载起确定性地持焦（框架按「编辑组件是否获焦」决定
        // 软键盘中/英模式）。onLoad 里 requestFocus 实测有竞态（两次冷启动一次成功
        // 一次失败），defaultFocus 是框架级保证，无竞态。XComponent 已移除 defaultFocus。
        .defaultFocus(true)
        .type(InputType.Normal)
        .width(1).height(1)
        .opacity(0)
        .hitTestBehavior(HitTestMode.None)
        // #78：系统提交通道兜底——IME 已确认文本除 controller 监听器外还会写进持焦
        // 编辑组件自身，onChange 必触发（组件级回调，不依赖 client 注册状态）。
        .onChange((text: string): void => { this.anchorTextChanged(text); })
        // 窗口夺回焦点时框架会把焦点拉回锚点（AceFocus WinFocusMove onBlur→onFocus）。
        // 系统侧被抢自愈的第二触发点：此刻若「应用想要键盘但键盘未显示」再自愈一次，
        // 覆盖抢焦点发生在后台、status HIDE 自愈未能弹出面板的情形。
        .onFocus((): void => {
          // 锚点每次获焦都重置自愈计数：封顶只应拦「连续无效自愈」，不应永久熄灭。
          this.imeHealTries = 0;
          this.imeDiag('anchor onFocus');
          if (this.alive && this.imeWanted && !this.imeShown) { this.scheduleImeHeal(); }
        })
        .onKeyEvent((event: KeyEvent): boolean => {
          // 总纲 §68 模式 A/C：本组件持焦期间硬件键事件派发到此处。拦截
          // Backspace(2055)/ForwardDel(2071) 并转发 native（native 已映射为
          // egui Key::Backspace/Delete）。
          if (!this.alive) { return false; }
          let down: boolean = event.type === KeyType.Down;
          if (event.keyCode === 2072 || event.keyCode === 2073) { this.keyCtrl = down; }
          else if (event.keyCode === 2047 || event.keyCode === 2048) { this.keyShift = down; }
          else if (event.keyCode === 2045 || event.keyCode === 2046) { this.keyAlt = down; }
          if (event.keyCode === 2055 || event.keyCode === 2071) {
            if (down) {
              // 物理键按下：转发 key 事件 + 设去重哨兵（onChange 减量靠它去重）。
              this.recentDelTs = Date.now();
              this.recentDelLen = -1;
              this.imeDiag(`anchor del key code=${event.keyCode} down=${down}`);
              native.input(JSON.stringify({
                kind: 'key', code: event.keyCode, action: 0,
                ctrl: this.keyCtrl, shift: this.keyShift, alt: this.keyAlt, text: ''
              }));
              return true;
            }
            // #78 退格修复：软键盘面板退格只来单条非 Down 事件（真机实证 down=false、
            // 无伴随按下）。孤立「释放」在 egui 无效（无前置按下），且设哨兵会误杀
            // onChange 减量分支——而 onChange 减量（fwdDelete → push_ime delete →
            // Rust 推完整 Backspace press+release）才是软键盘退格的可靠删除通道。
            // 故非按下事件不转发、不设哨兵，交给 onChange。
            this.imeDiag(`anchor del key up-only code=${event.keyCode} -> onChange`);
            return true;
          }
          // 硬件/远程键盘字符键（含 TwinDesk 转发的 PC 敲键）：软键盘面板未显示时
          // 这是字符到达应用的唯一路径，转发并消费（return true）——否则字符被
          // 默认行为写进本不可见锚点或静默丢弃（用户实测「输入不了字符」根因）。
          // 面板已真实显示（imePanelShown=true）时字符走 IME 引擎 insertText/组合
          // 路径，此处不重复转发，避免双输入；面板未显示时本转发是唯一字符通路。
          if (down && !this.imePanelShown) {
            // keyText 对注入/外置按键为空（SolidCraft 真机实证），改用 keycode
            // 连续区间主映射：A-Z=2017-2042、0-9=2000-2009、空格=2050；keyText 仅兜底。
            let ch: string = this.hwKeyChar(event.keyCode);
            if (ch.length === 0) {
              const kt: string = event.keyText;
              if (kt.length === 1 && kt.charCodeAt(0) >= 32) { ch = kt; }
            }
            if (ch.length > 0) {
              console.info(`CADCraft IME hw key commit code=${event.keyCode} ch=${JSON.stringify(ch)}`);
              this.imeDiag(`anchor onKeyEvent hw commit code=${event.keyCode} ch=${JSON.stringify(ch)}`);
              this.fwdCommit(ch);
              this.fwdSinceBase += ch.length;
              return true;
            }
          }
          return false;
        })
        .onBlur((): void => {
          // 焦点离开锚点时复位修饰键，避免 Ctrl/Shift/Alt 状态粘住（总纲 §68）。
          this.keyCtrl = false; this.keyShift = false; this.keyAlt = false;
          if (this.imeAttached) {
            this.imeAttached = false;
            this.imeShown = false;
            this.imePanelShown = false;
            console.info('CADCraft IME anchor blurred, binding reset');
          }
          // 对齐 SolidCraft：blur 后不主动重抢焦点（避免焦点震荡干扰 IME 会话）。窗口
          // 夺回焦点时框架自然把焦点拉回锚点；系统侧抢焦由 scheduleImeHeal 兜底。
        })
      if (this.startupVisible) {
        Column() {
          Column({ space: 18 }) {
            Image($r('app.media.app_icon')).width(76).height(76).borderRadius(18)
            Text('CADCraft').fontSize(30).fontWeight(FontWeight.Medium).fontColor('#F4F4F5')
            Row({ space: 10 }) {
              LoadingProgress().width(18).height(18).color('#A5BFFF')
              Text(this.initialized ? '正在启动编辑器…' : '正在准备文档目录…')
                .fontSize(14).fontColor('#B8BAC2')
            }
          }
        }
        .width('100%').height('100%').justifyContent(FlexAlign.Center)
        .backgroundColor('#10203F').opacity(this.startupOpacity)
        .hitTestBehavior(HitTestMode.Block)
      }
      if (this.failure.length > 0) {
        Column() {
          Text('CADCraft 原生运行错误').fontSize(20).fontColor('#FFFFFF')
          Text(this.failure).fontSize(14).fontColor('#FFFFFF').margin({ top: 12 })
          if (!this.initialized) {
            Button('重试').onClick((): void => { this.failure = ''; this.initializeHost(this.generation); })
          } else {
            Button('关闭提示').onClick((): void => { this.failure = ''; })
          }
        }.padding(24).backgroundColor('#DD262626').borderRadius(8).width('80%')
      }
    }.width('100%').height('100%').backgroundColor('#262626')
  }
}
