/**
 * 主题管理：支持 跟随系统 / 浅色 / 深色，本地 Preferences 持久化，
 * 同步更新 ApplicationContext.colorMode、ThemeControl、主窗口背景与状态栏前景色。
 */

import { bundleManager, common, Configuration, ConfigurationConstant } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ThemeControl, window } from '@kit.ArkUI';

export type ThemePreference = 'system' | 'light' | 'dark';
export type ResolvedTheme = 'light' | 'dark';

const DOMAIN = 0x0000;
const PREFS_NAME = 'tentacle_theme';
const PREF_KEY = 'theme_pref';
const LIGHT_ICON_NAME = 'light_theme';
const MIN_ALTERNATE_ICON_API = 26;
const ERR_NO_ALTERNATE_ICON_ENABLED = 17700309;

function normalizePreference(raw: string): ThemePreference {
  if (raw === 'light' || raw === 'dark' || raw === 'system') {
    return raw;
  }
  return 'system';
}

export class ThemeManager {
  private static instance: ThemeManager | null = null;
  private context: common.UIAbilityContext | null = null;
  private prefs: preferences.Preferences | null = null;
  private mainWindow: window.Window | null = null;
  private pref: ThemePreference = 'system';
  private resolved: ResolvedTheme = 'dark';
  private osColorMode: ConfigurationConstant.ColorMode = ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  private iconSyncRunning: boolean = false;
  private iconSyncPending: boolean = false;

  static getInstance(): ThemeManager {
    if (ThemeManager.instance === null) {
      ThemeManager.instance = new ThemeManager();
    }
    return ThemeManager.instance;
  }

  init(context: common.UIAbilityContext): void {
    this.context = context;
    const currentMode = context.config.colorMode;
    if (currentMode === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT ||
      currentMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK) {
      this.osColorMode = currentMode;
    }
    try {
      this.prefs = preferences.getPreferencesSync(context, { name: PREFS_NAME });
      const saved = this.prefs.getSync(PREF_KEY, 'system');
      this.pref = normalizePreference(typeof saved === 'string' ? saved : 'system');
    } catch (err) {
      hilog.error(DOMAIN, 'ThemeManager', 'Failed to read theme preference: %{public}s', JSON.stringify(err));
      this.pref = 'system';
    }
    this.apply();
  }

  attachWindow(win: window.Window): void {
    this.mainWindow = win;
    this.applyWindowAppearance();
  }

  detachWindow(): void {
    this.mainWindow = null;
  }

  getPreference(): ThemePreference {
    return this.pref;
  }

  getResolvedTheme(): ResolvedTheme {
    return this.resolved;
  }

  setPreference(next: ThemePreference): void {
    this.pref = next;
    try {
      if (this.prefs !== null) {
        this.prefs.putSync(PREF_KEY, next);
        this.prefs.flush().catch(() => {});
      }
    } catch (err) {
      hilog.error(DOMAIN, 'ThemeManager', 'Failed to persist theme preference: %{public}s', JSON.stringify(err));
    }
    this.apply();
  }

  toggleQuick(): void {
    const next: ThemePreference = this.resolved === 'dark' ? 'light' : 'dark';
    this.setPreference(next);
  }

  onConfigurationUpdate(config: Configuration): void {
    const mode = config.colorMode;
    if (mode !== ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT &&
      mode !== ConfigurationConstant.ColorMode.COLOR_MODE_DARK) {
      return;
    }
    if (this.pref === 'system') {
      this.osColorMode = mode;
      const nextResolved: ResolvedTheme = mode === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT ? 'light' : 'dark';
      if (nextResolved !== this.resolved) {
        this.resolved = nextResolved;
        this.syncStorageAndControls();
      }
    }
  }

  private apply(): void {
    const ctx = this.context;
    if (ctx !== null) {
      const targetMode = this.pref === 'light'
        ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
        : this.pref === 'dark'
          ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
          : ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
      try {
        ctx.getApplicationContext().setColorMode(targetMode);
      } catch (err) {
        hilog.error(DOMAIN, 'ThemeManager', 'Failed to set colorMode: %{public}s', JSON.stringify(err));
      }
    }
    if (this.pref === 'light') {
      this.resolved = 'light';
    } else if (this.pref === 'dark') {
      this.resolved = 'dark';
    } else {
      const mode = ctx?.config.colorMode;
      const effective = (mode === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT ||
        mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK) ? mode : this.osColorMode;
      this.resolved = effective === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT ? 'light' : 'dark';
    }
    this.syncStorageAndControls();
  }

  private syncStorageAndControls(): void {
    AppStorage.setOrCreate('themePref', this.pref);
    AppStorage.setOrCreate('resolvedTheme', this.resolved);
    this.applyDefaultTheme();
    this.applyWindowAppearance();
    this.syncDesktopIcon();
  }

  private syncDesktopIcon(): void {
    if (deviceInfo.sdkApiVersion < MIN_ALTERNATE_ICON_API) {
      return;
    }
    if (this.iconSyncRunning) {
      this.iconSyncPending = true;
      return;
    }
    this.flushDesktopIconSync();
  }

  private async flushDesktopIconSync(): Promise<void> {
    this.iconSyncRunning = true;
    try {
      do {
        this.iconSyncPending = false;
        const targetName = this.resolved === 'light' ? LIGHT_ICON_NAME : '';
        await this.applyDesktopIcon(targetName);
      } while (this.iconSyncPending);
    } finally {
      this.iconSyncRunning = false;
    }
  }

  private async applyDesktopIcon(targetName: string): Promise<void> {
    if (deviceInfo.sdkApiVersion < MIN_ALTERNATE_ICON_API) {
      return;
    }
    try {
      const icons = await bundleManager.getAlternateIcons();
      let currentName = '';
      for (let i = 0; i < icons.length; i++) {
        if (icons[i].enabled) {
          currentName = icons[i].iconName;
          break;
        }
      }
      if (currentName === targetName) {
        return;
      }
      await bundleManager.setAlternateIcon(targetName);
      hilog.info(DOMAIN, 'ThemeManager', 'Desktop icon switched to %{public}s',
        targetName.length > 0 ? targetName : 'default_dark');
    } catch (err) {
      const code = (err as BusinessError).code;
      if (targetName.length === 0 && code === ERR_NO_ALTERNATE_ICON_ENABLED) {
        return;
      }
      hilog.error(DOMAIN, 'ThemeManager', 'Failed to switch desktop icon (%{public}s): %{public}s',
        targetName.length > 0 ? targetName : 'default_dark', JSON.stringify(err));
    }
  }

  private applyDefaultTheme(): void {
    try {
      if (this.resolved === 'light') {
        ThemeControl.setDefaultTheme({
          colors: {
            brand: '#C85C3A',
            fontPrimary: '#241F1A',
            fontSecondary: '#665D52',
            fontTertiary: '#8C8274',
            fontFourth: '#8C8274',
            fontEmphasize: '#C85C3A',
            fontOnPrimary: '#FFFFFF',
            iconEmphasize: '#C85C3A',
            backgroundPrimary: '#FAF7F2',
            backgroundSecondary: '#FFFFFF',
            backgroundTertiary: '#F5EFE6',
            compBackgroundPrimary: '#EAE2D5',
            compBackgroundSecondary: '#FFFFFF',
            compBackgroundTertiary: '#F5EFE6',
            compBackgroundEmphasize: '#C85C3A',
            compEmphasizeSecondary: '#1FC85C3A',
            compEmphasizeTertiary: '#14C85C3A'
          }
        });
      } else {
        ThemeControl.setDefaultTheme({
          colors: {
            brand: '#D97757',
            fontPrimary: '#E9E2D7',
            fontSecondary: '#B9AE9F',
            fontTertiary: '#A59B8D',
            fontFourth: '#A59B8D',
            fontEmphasize: '#D97757',
            fontOnPrimary: '#FFFFFF',
            iconEmphasize: '#D97757',
            backgroundPrimary: '#201B16',
            backgroundSecondary: '#29241E',
            backgroundTertiary: '#332B21',
            compBackgroundPrimary: '#332B21',
            compBackgroundSecondary: '#292219',
            compBackgroundTertiary: '#29241E',
            compBackgroundEmphasize: '#D97757',
            compEmphasizeSecondary: '#33D97757',
            compEmphasizeTertiary: '#1AD97757'
          }
        });
      }
    } catch (err) {
      hilog.error(DOMAIN, 'ThemeManager', 'Failed to apply default theme: %{public}s', JSON.stringify(err));
    }
  }

  private applyWindowAppearance(): void {
    const win = this.mainWindow;
    if (win === null) {
      return;
    }
    const isLight = this.resolved === 'light';
    try {
      win.setWindowBackgroundColor(isLight ? '#FAF7F2' : '#201B16');
      win.setWindowSystemBarProperties({
        statusBarContentColor: isLight ? '#241F1A' : '#E9E2D7',
        navigationBarContentColor: isLight ? '#241F1A' : '#E9E2D7'
      });
    } catch (err) {
      hilog.error(DOMAIN, 'ThemeManager', 'Failed to set window appearance: %{public}s', JSON.stringify(err));
    }
  }
}
