import { common } from '@kit.AbilityKit';
import { reminderAgentManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { pushService } from '@kit.PushKit';
import { PhoneAction, validatePhoneAlarm } from '../model/PhoneProtocol';

export class PhoneNative {
  private context: common.UIAbilityContext;
  constructor(context: common.UIAbilityContext) { this.context = context; }

  async enableNotifications(): Promise<void> {
    await notificationManager.requestEnableNotification(this.context);
  }

  async pushToken(): Promise<string> { return pushService.getToken(); }

  async createAlarm(action: PhoneAction): Promise<number> {
    validatePhoneAlarm(action, Date.now());
    const date = new Date(action.at);
    const alarm: reminderAgentManager.ReminderRequestCalendar = {
      reminderType: reminderAgentManager.ReminderType.REMINDER_TYPE_CALENDAR,
      dateTime: {
        year: date.getFullYear(), month: date.getMonth() + 1, day: date.getDate(),
        hour: date.getHours(), minute: date.getMinutes(), second: date.getSeconds()
      },
      title: 'Tentacle 闹钟', content: action.title, expiredContent: action.title,
      ringDuration: 60, snoozeTimes: 3, timeInterval: 300,
      notificationId: Math.floor(Math.random() * 2000000000) + 1,
      wantAgent: { pkgName: this.context.applicationInfo.name, abilityName: 'EntryAbility' },
      actionButton: [
        { title: '关闭', type: reminderAgentManager.ActionButtonType.ACTION_BUTTON_TYPE_CLOSE },
        { title: '稍后提醒', type: reminderAgentManager.ActionButtonType.ACTION_BUTTON_TYPE_SNOOZE }
      ]
    };
    return reminderAgentManager.publishReminder(alarm);
  }

  async cancelAlarm(id: number): Promise<void> { await reminderAgentManager.cancelReminder(id); }
}