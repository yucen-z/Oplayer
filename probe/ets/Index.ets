import hego from 'libhego.so';
import { BusinessError } from '@kit.BasicServicesKit';

interface LogLine {
  text: string;
  ok: boolean;
}

@Entry
@Component
struct Index {
  @State logs: LogLine[] = [];
  @State running: boolean = false;

  push(text: string, ok: boolean = true) {
    const line: LogLine = { text: `${new Date().toLocaleTimeString()}  ${text}`, ok: ok };
    this.logs = [line].concat(this.logs);
  }

  runStep(title: string, fn: () => string) {
    try {
      this.push(`${title}: ${fn()}`);
    } catch (e) {
      const err = e as BusinessError;
      this.push(`${title} 抛异常: ${err.message}`, false);
    }
  }

  build() {
    Column({ space: 12 }) {
      Text('Go 探针').fontSize(20).fontWeight(FontWeight.Medium)
      Text('按顺序点，哪一步挂掉就说明卡在哪')
        .fontSize(12).fontColor('#666')

      Button('1. diag —— 能不能 dlopen')
        .width('100%')
        .onClick(() => this.runStep('diag', () => hego.diag()))

      Button('2. add(1,2) —— 最简单的 C ABI 调用')
        .width('100%')
        .onClick(() => this.runStep('add', () => `${hego.add(1, 2)}`))

      Button('3. ping(256) —— goroutine 调度')
        .width('100%')
        .onClick(() => this.runStep('ping', () => `${hego.ping(256)}`))

      Row({ space: 8 }) {
        Button('4. startHttp(5244)')
          .layoutWeight(1)
          .onClick(() => {
            const r = hego.startHttp(5244);
            this.push(`startHttp: ${r}（0=成功，2=端口占用/被禁）`, r === 0);
            this.running = r === 0;
          })
        Button('stop')
          .width(80)
          .enabled(this.running)
          .onClick(() => {
            const r = hego.stopHttp();
            this.push(`stopHttp: ${r}`);
            this.running = false;
          })
      }
      .width('100%')

      Button('5. readFile —— 沙箱写入')
        .width('100%')
        .onClick(() => {
          const dir = getContext(this).filesDir;
          this.runStep('readFile', () => `${hego.readFile(dir)} 字节（${dir}）`);
        })

      Divider().margin({ top: 4 })

      List({ space: 6 }) {
        ForEach(this.logs, (item: LogLine) => {
          ListItem() {
            Text(item.text)
              .fontSize(12)
              .fontColor(item.ok ? '#1a1a1a' : '#c0392b')
              .width('100%')
          }
        }, (item: LogLine) => item.text)
      }
      .layoutWeight(1)
      .width('100%')
    }
    .padding(16)
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
