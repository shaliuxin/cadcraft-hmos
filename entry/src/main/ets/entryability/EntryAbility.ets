import native from 'libcadcraft.so';
import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { publishSystemTheme, systemThemeFromColorMode } from '../SystemTheme';

class SystemThemeInput {
  kind: string = 'system_theme';
  text: string = '';
  constructor(text: string) { this.text = text; }
}

export default class EntryAbility extends UIAbility {
  private syncSystemTheme(colorMode: number | undefined): void {
    const theme = systemThemeFromColorMode(colorMode);
    publishSystemTheme(theme);
    // Push live changes into the native worker; init also carries the first value.
    try {
      native.input(JSON.stringify(new SystemThemeInput(theme)));
    } catch (error) {
      console.info('System theme input unavailable before native init');
    }
  }

  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    this.syncSystemTheme(this.context.config?.colorMode);
    console.info('CADCraft native ability created');
  }

  onNewWant(want: Want): void {
    // A file opened from the system shares its URI through startAbility; the page drains it on load.
    if (want?.uri) {
      AppStorage.setOrCreate('cadcraftOpenWant', want.uri);
    }
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    this.syncSystemTheme(newConfig.colorMode);
  }

  onForeground(): void {
    native.active(true);
  }

  onBackground(): void {
    native.active(false);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    if (AppStorage.get<string>('cadcraftSystemTheme') === undefined) {
      this.syncSystemTheme(this.context.config?.colorMode);
    }
    // 总纲 §49 关窗保存确认铁律：系统 × 触发 windowWillClose，必须拦截（return true）
    // 并转发 native.close() → Rust 关窗守卫（有未保存文档弹「是否保存」，无则放行退出）。
    // 不拦截则系统直接销毁 ability，未保存数据静默丢失（用户实测缺陷 #80 根因①）。
    try {
      const mainWindow = windowStage.getMainWindowSync();
      mainWindow.on('windowWillClose', async (): Promise<boolean> => {
        console.info('CADCraft windowWillClose intercepted, forwarding to native close guard');
        try {
          native.close();
          return true;
        } catch (error) {
          console.warn(`CADCraft native.close failed: ${(error as Error).message}`);
          return false;
        }
      });
    } catch (error) {
      console.warn(`CADCraft windowWillClose subscribe failed: ${(error as Error).message}`);
    }
    windowStage.loadContent('pages/Index', (error: BusinessError) => {
      if (error.code) {
        console.error(`CADCraft page failed: ${error.code} ${error.message}`);
      }
    });
  }
}
