/*
 * Copyright (c) 2026 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { PhoneIntegration } from '../service/PhoneIntegration';
import { StackChanBleRelay } from '../service/StackChanBleRelay';
import { TentacleApi } from '../service/TentacleApi';
import { ThemeManager } from '../service/ThemeManager';

const DOMAIN = 0x0000;

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try { PhoneIntegration.getInstance().init(this.context); }
    catch (_) { AppStorage.setOrCreate('phoneStatus', '手机能力初始化失败，普通聊天仍可使用'); }
    try { StackChanBleRelay.getInstance().init(this.context); }
    catch (_) {}
    ThemeManager.getInstance().init(this.context);
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    ThemeManager.getInstance().onConfigurationUpdate(newConfig);
  }

  onDestroy(): void {
    PhoneIntegration.getInstance().foregroundChanged(false);
    StackChanBleRelay.getInstance().disconnectAll('应用已关闭');
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // Main window is created, set main page for this ability
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageCreate');

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'testTag', 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'testTag', 'Succeeded in loading the content.');
      // 窗口底色与状态栏前景随浅/深色主题同步
      windowStage.getMainWindow((werr, win) => {
        if (werr.code) {
          return;
        }
        ThemeManager.getInstance().attachWindow(win);
      });
    });
  }

  onWindowStageDestroy(): void {
    // Main window is destroyed, release UI related resources
    ThemeManager.getInstance().detachWindow();
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    PhoneIntegration.getInstance().foregroundChanged(true);
    StackChanBleRelay.getInstance().foregroundChanged(true);
    if (AppStorage.get<boolean>('connected') === true) { TentacleApi.getInstance().resumeChat(); }
    // Ability has brought to foreground
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onForeground');
  }

  onBackground(): void {
    PhoneIntegration.getInstance().foregroundChanged(false);
    StackChanBleRelay.getInstance().foregroundChanged(false);
    // Ability has back to background
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
  }
}
