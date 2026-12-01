import {
  FsItem,
  FileLink,
  FsListResult,
  OpenListError,
  fsListPage,
  fsGet,
  fsRemove,
  fsRename,
  joinPath,
  crumbs,
  parentOf,
  fmtSize,
  isVideo
} from '../common/OpenList';
import { SPRING_UI, SPRING_FAST } from '../common/Motion';
import { diagWarn } from '../common/DiagLog';
import { preferences } from '@kit.ArkData';
import { bundleManager } from '@kit.AbilityKit';

interface RecentItem {
  dir: string;
  name: string;
  pos: number;
  dur: number;
  at: number;
}

class FsDataSource implements IDataSource {
  private data: FsItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.data.length;
  }

  getData(index: number): FsItem {
    return this.data[index];
  }

  setData(items: FsItem[]): void {
    this.data = items;
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }
}

const BG: string = '#F1F3F5';
const CARD: string = '#FFFFFF';
const TEXT: string = '#182431';
const TEXT2: string = '#99000000';
const TEXT3: string = '#66000000';
const LINE: string = '#0D000000';
const BLUE: string = '#0A59F7';
const PAGE_SIZE: number = 200;

@Component
export struct FileBrowser {
  @Link @Watch('onPathChanged') path: string;
  @Link renameOpen: boolean;
  onPlay: (url: string, title: string, dir: string) => void = () => {
  };
  onSettings: () => void = () => {
  };

  private allItems: FsItem[] = [];
  private dataSource: FsDataSource = new FsDataSource();
  private disposed: boolean = false;
  private loadSeq: number = 0;
  private recentSeq: number = 0;
  private scrollY: number = 0;
  private curPage: number = 1;
  private loadingMore: boolean = false;

  @State visibleCount: number = 0;
  @State totalItems: number = 0;
  @State crumbList: string[] = [];
  @State loading: boolean = false;
  @State err: string = '';
  @State kw: string = '';
  @State busy: boolean = false;
  @StorageProp('safeTop') safeTop: number = 0;
  @StorageProp('safeBottom') safeBottom: number = 0;

  // 底部导航：文件 / 最近 / 关于
  @State navTab: string = 'files';
  @State navIdx: number = 0;
  @State navW: number = 0;
  @State navHidden: boolean = false;
  @State refreshing: boolean = false;
  @State recent: RecentItem[] = [];
  @State recentLoading: boolean = false;

  @State renameFrom: string = '';
  @State renameText: string = '';
  @State appVersion: string = '';

  aboutToAppear() {
    this.disposed = false;
    this.crumbList = crumbs(this.path);
    this.load(false);
    this.loadAppVersion();
  }

  // 版本号从安装包读取，避免改 app.json5 后关于页忘记同步
  private async loadAppVersion(): Promise<void> {
    try {
      const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT
      );
      if (!this.disposed) {
        this.appVersion = info.versionName;
      }
    } catch (e) {
      diagWarn('FileBrowser', `getBundleInfoForSelf failed: ${(e as Error).message ?? ''}`);
    }
  }

  aboutToDisappear() {
    this.disposed = true;
    this.loadSeq++;
    this.recentSeq++;
  }

  onPathChanged() {
    this.kw = '';
    this.crumbList = crumbs(this.path);
    this.scrollY = 0;
    this.navHidden = false;
    this.load(false);
  }

  private showToast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 2200 });
    } catch (e) {
      // 忽略
    }
  }

  private rebuildFiltered(): void {
    let list: FsItem[] = this.allItems;
    if (this.kw.length > 0) {
      const k: string = this.kw.toLowerCase();
      list = this.allItems.filter((it: FsItem) => it.name.toLowerCase().indexOf(k) >= 0);
    }
    this.dataSource.setData(list);
    this.visibleCount = list.length;
  }

  /**
   * List.onDidScroll 传入的是当前帧的增量位移（非绝对 Y）。
   * 累加估算当前位置，下滑超过阈值收起底栏，回滑或到顶立即显示。
   */
  private onListScrollDelta(deltaY: number): void {
    this.scrollY = Math.max(0, this.scrollY + deltaY);
    if (this.scrollY <= 12) {
      if (this.navHidden) {
        this.navHidden = false;
      }
      return;
    }
    if (deltaY > 4 && this.scrollY > 48) {
      if (!this.navHidden) {
        this.navHidden = true;
      }
    } else if (deltaY < -4) {
      if (this.navHidden) {
        this.navHidden = false;
      }
    }
  }

  private fmtT(sec: number): string {
    if (!Number.isFinite(sec) || sec < 0) {
      return '--:--';
    }
    const t: number = Math.floor(sec);
    const h: number = Math.floor(t / 3600);
    const m: number = Math.floor((t % 3600) / 60);
    const ss: number = t % 60;
    const pad = (n: number): string => n < 10 ? `0${n}` : `${n}`;
    return h > 0 ? `${h}:${pad(m)}:${pad(ss)}` : `${m}:${pad(ss)}`;
  }

  private async loadRecent(): Promise<void> {
    const seq: number = ++this.recentSeq;
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    this.recentLoading = true;
    try {
      const pref = await preferences.getPreferences(ctx, 'play_history');
      if (this.disposed || seq !== this.recentSeq) {
        return;
      }
      const all: ESObject = await pref.getAll();
      if (this.disposed || seq !== this.recentSeq) {
        return;
      }
      const keys: string[] = Object.keys(all as object);
      const out: RecentItem[] = [];
      for (let i = 0; i < keys.length; i++) {
        const k: string = keys[i];
        if (!k.startsWith('h|')) {
          continue;
        }
        const raw: ESObject = (all as ESObject)[k];
        if (typeof raw !== 'string') {
          continue;
        }
        try {
          const o: ESObject = JSON.parse(raw as string);
          let dir: string = typeof o.dir === 'string' ? (o.dir as string) : '';
          let name: string = typeof o.name === 'string' ? (o.name as string) : '';
          if (name.length === 0) {
            const rest: string = k.substring(2);
            const cut: number = rest.lastIndexOf('|');
            if (cut < 0) {
              continue;
            }
            dir = rest.substring(0, cut);
            name = rest.substring(cut + 1);
          }
          const pos: number = Number(o.pos);
          const dur: number = Number(o.dur);
          const at: number = Number(o.at);
          if (Number.isFinite(pos) && pos > 0 && name.length > 0) {
            out.push({
              dir: dir.length > 0 ? dir : '/',
              name: name,
              pos: pos,
              dur: Number.isFinite(dur) && dur >= 0 ? dur : 0,
              at: Number.isFinite(at) ? at : 0
            });
          }
        } catch (e) {
          // 跳过损坏记录
        }
      }
      out.sort((a: RecentItem, b: RecentItem): number => b.at - a.at);
      this.recent = out.slice(0, 50);
    } catch (e) {
      if (!this.disposed && seq === this.recentSeq) {
        this.recent = [];
      }
    } finally {
      if (!this.disposed && seq === this.recentSeq) {
        this.recentLoading = false;
      }
    }
  }

  private async playRecent(it: RecentItem): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const link: FileLink = await fsGet(joinPath(it.dir, it.name));
      if (this.disposed) {
        return;
      }
      if (link.raw_url.length > 0) {
        this.path = it.dir;
        this.navTab = 'files';
        this.navIdx = 0;
        this.onPlay(link.raw_url, it.name, it.dir);
      } else {
        this.showToast('拿不到播放地址');
      }
    } catch (e) {
      this.showToast('打开失败：' + (e as Error).message);
    } finally {
      if (!this.disposed) {
        this.busy = false;
      }
    }
  }

  async load(isPullRefresh: boolean = false): Promise<void> {
    const seq: number = ++this.loadSeq;
    const reqPath: string = this.path;
    if (!isPullRefresh) {
      this.loading = true;
    }
    this.err = '';
    this.curPage = 1;
    try {
      const res: FsListResult = await fsListPage(reqPath, 1, PAGE_SIZE, isPullRefresh);
      if (this.disposed || seq !== this.loadSeq || reqPath !== this.path) {
        return;
      }
      const arr: FsItem[] = res.items;
      arr.sort((a: FsItem, b: FsItem) => {
        if (a.is_dir !== b.is_dir) {
          return a.is_dir ? -1 : 1;
        }
        return a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: 'base' });
      });
      this.allItems = arr;
      this.totalItems = res.total;
      this.rebuildFiltered();
    } catch (e) {
      if (this.disposed || seq !== this.loadSeq || reqPath !== this.path) {
        return;
      }
      diagWarn('Browser', `load(${reqPath}) failed: ${(e as Error).message}`);
      if (isPullRefresh && this.allItems.length > 0) {
        this.showToast('刷新失败：' + (e as Error).message);
      } else {
        this.err = (e as Error).message;
        this.allItems = [];
        this.totalItems = 0;
        this.rebuildFiltered();
      }
    } finally {
      if (!this.disposed && seq === this.loadSeq) {
        this.loading = false;
      }
    }
  }

  private async loadMore(): Promise<void> {
    if (this.loadingMore || this.allItems.length >= this.totalItems) {
      return;
    }
    this.loadingMore = true;
    const seq: number = this.loadSeq;
    const reqPath: string = this.path;
    const nextPage: number = this.curPage + 1;
    try {
      const res: FsListResult = await fsListPage(reqPath, nextPage, PAGE_SIZE, false);
      if (this.disposed || seq !== this.loadSeq || reqPath !== this.path) {
        return;
      }
      this.curPage = nextPage;
      this.allItems = this.allItems.concat(res.items);
      this.totalItems = res.total;
      this.rebuildFiltered();
    } catch (e) {
      diagWarn('Browser', `loadMore(${reqPath}, p=${nextPage}) failed: ${(e as Error).message}`);
      this.showToast('加载更多失败：' + (e as Error).message);
    } finally {
      this.loadingMore = false;
    }
  }

  up() {
    if (this.crumbList.length === 0) {
      return;
    }
    this.path = parentOf(this.path, 1);
  }

  async open(it: FsItem): Promise<void> {
    if (this.busy) {
      return;
    }
    if (it.is_dir) {
      this.path = joinPath(this.path, it.name);
      return;
    }
    if (!isVideo(it.name)) {
      this.showToast('这个文件不是视频，暂不支持打开');
      return;
    }
    const curDir: string = this.path;
    this.busy = true;
    try {
      const link: FileLink = await fsGet(joinPath(curDir, it.name));
      if (this.disposed) {
        return;
      }
      if (link.raw_url.length === 0) {
        this.showToast('拿不到播放地址：' + link.provider);
      } else {
        this.onPlay(link.raw_url, it.name, curDir);
      }
    } catch (e) {
      diagWarn('Browser', `fsGet(${curDir}/${it.name}) failed: ${(e as Error).message}`);
      this.showToast('取直链失败：' + (e as Error).message);
    } finally {
      if (!this.disposed) {
        this.busy = false;
      }
    }
  }

  beginRename(it: FsItem) {
    this.renameFrom = it.name;
    this.renameText = it.name;
    this.renameOpen = true;
  }

  private formatWriteError(prefix: string, e: Object): string {
    if (e instanceof OpenListError && (e.code === 401 || e.code === 403)) {
      return `${prefix}：当前为访客权限，请到设置 → 网页版登录操作`;
    }
    return `${prefix}：${(e as Error).message}`;
  }

  async doRename(): Promise<void> {
    if (this.busy) {
      return;
    }
    const nn: string = this.renameText.trim();
    if (nn.length === 0 || nn === this.renameFrom) {
      this.renameOpen = false;
      return;
    }
    if (nn.indexOf('/') >= 0 || nn.indexOf('\\') >= 0 || nn === '.' || nn === '..') {
      this.showToast('文件名不能包含斜杠或相对路径');
      return;
    }
    this.renameOpen = false;
    this.busy = true;
    const reqPath: string = this.path;
    try {
      await fsRename(joinPath(reqPath, this.renameFrom), nn);
      if (!this.disposed && reqPath === this.path) {
        await this.load(true);
      }
    } catch (e) {
      diagWarn('Browser', `fsRename failed: ${(e as Error).message}`);
      this.showToast(this.formatWriteError('重命名失败', e as Object));
    } finally {
      if (!this.disposed) {
        this.busy = false;
      }
    }
  }

  confirmRemove(it: FsItem) {
    this.getUIContext().showAlertDialog({
      title: '删除',
      message: it.is_dir ? `删除文件夹「${it.name}」及其全部内容？` : `删除「${it.name}」？`,
      primaryButton: {
        value: '取消',
        action: () => {
        }
      },
      secondaryButton: {
        value: '删除',
        fontColor: '#E84026',
        action: () => {
          this.doRemove(it);
        }
      }
    });
  }

  async doRemove(it: FsItem): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    const reqPath: string = this.path;
    try {
      await fsRemove(reqPath, it.name);
      if (!this.disposed && reqPath === this.path) {
        await this.load(true);
      }
    } catch (e) {
      this.showToast(this.formatWriteError('删除失败', e as Object));
    } finally {
      if (!this.disposed) {
        this.busy = false;
      }
    }
  }

  private recentDirLabel(dir: string): string {
    if (dir === '/' || dir.length === 0) {
      return '根目录';
    }
    const seg: string = dir.substring(dir.lastIndexOf('/') + 1);
    return seg.length > 0 ? seg : '根目录';
  }

  @Builder
  ItemMenu(name: string, isDir: boolean) {
    Menu() {
      MenuItem({ content: '重命名', startIcon: $r('sys.symbol.pencil_tip') })
        .onClick(() => {
          this.beginRename({ name: name, size: 0, is_dir: isDir, modified: '' });
        })
      MenuItem({ content: '删除', startIcon: $r('sys.symbol.trash') })
        .onClick(() => {
          this.confirmRemove({ name: name, size: 0, is_dir: isDir, modified: '' });
        })
    }
  }

  @Builder
  Header() {
    Column() {
      Row() {
        if (this.crumbList.length > 0) {
          Column() {
            SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(20).fontColor([TEXT])
          }
          .width(40)
          .height(40)
          .borderRadius(20)
          .backgroundColor(CARD)
          .justifyContent(FlexAlign.Center)
          .margin({ right: 8 })
          .onClick(() => {
            this.up();
          })
        }
        Column() {
          Text(this.crumbList.length === 0 ? '文件' : this.crumbList[this.crumbList.length - 1])
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
            .fontColor(TEXT)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Text(this.crumbList.length === 0 ? '全部网盘' : '根目录 / ' + this.crumbList.join(' / '))
            .fontSize(12)
            .fontColor(TEXT3)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ top: 2 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .margin({ left: this.crumbList.length > 0 ? 4 : 0 })
      }
      .width('100%')
      .padding({ left: 0, right: 8, top: 10, bottom: 6 })

      Row() {
        SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(17).fontColor([TEXT3]).margin({ left: 14 })
        TextInput({ text: this.kw, placeholder: '搜索当前目录' })
          .fontSize(14)
          .fontColor(TEXT)
          .placeholderColor(TEXT3)
          .backgroundColor(Color.Transparent)
          .height(40)
          .layoutWeight(1)
          .margin({ left: 6 })
          .onChange((v: string) => {
            this.kw = v;
            this.rebuildFiltered();
          })
      }
      .width('100%')
      .height(40)
      .backgroundColor(CARD)
      .borderRadius(20)
      .margin({ top: 2, bottom: 10 })

      if (this.busy) {
        Row() {
          LoadingProgress().width(14).height(14).color(BLUE)
          Text('处理中…').fontSize(12).fontColor(TEXT2).margin({ left: 8 })
        }
        .width('100%')
        .height(28)
        .padding({ left: 12, right: 12 })
        .margin({ bottom: 6 })
        .backgroundColor(CARD)
        .borderRadius(12)
      }
    }
    .width('100%')
    .padding({ left: 12, right: 12 })
  }

  @Builder
  ItemRow(item: FsItem) {
    Row() {
      Stack() {
        SymbolGlyph(item.is_dir ? $r('sys.symbol.folder_fill')
          : (isVideo(item.name) ? $r('sys.symbol.play_circle_fill') : $r('sys.symbol.doc_text')))
          .fontSize(22)
          .fontColor([item.is_dir ? BLUE : (isVideo(item.name) ? '#0A59F7' : TEXT3)])
      }
      .width(40)
      .height(40)
      .borderRadius(12)
      .backgroundColor(item.is_dir ? '#0D0A59F7' : (isVideo(item.name) ? '#0D0A59F7' : '#0D000000'))
      .margin({ right: 12 })

      Column() {
        Text(item.name)
          .fontSize(15)
          .fontColor(TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .textAlign(TextAlign.Start)
        Row() {
          Text(item.is_dir ? '文件夹' : fmtSize(item.size))
            .fontSize(11)
            .fontColor(TEXT3)
          if (item.modified && item.modified.length >= 10) {
            Text(' · ' + item.modified.substring(0, 10))
              .fontSize(11)
              .fontColor(TEXT3)
          }
        }
        .width('100%')
        .margin({ top: 2 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (item.is_dir) {
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([TEXT3])
      }
    }
    .width('100%')
    .height(64)
    .padding({ left: 12, right: 12 })
    .backgroundColor(CARD)
    .borderRadius(16)
    .onClick(() => {
      this.open(item);
    })
    .bindContextMenu(this.ItemMenu(item.name, item.is_dir), ResponseType.LongPress)
  }

  @Builder
  NavItem(idx: number, key: string, iconOn: Resource, iconOff: Resource, label: string) {
    Column() {
      SymbolGlyph(this.navTab === key ? iconOn : iconOff)
        .fontSize(24)
        .fontColor([this.navTab === key ? BLUE : '#6B7075'])
        .animation({ curve: SPRING_UI })
      Text(label)
        .fontSize(11)
        .fontColor(this.navTab === key ? BLUE : '#6B7075')
        .margin({ top: 1 })
    }
    .layoutWeight(1)
    .height(48)
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      this.scrollY = 0;
      this.navHidden = false;
      this.navTab = key;
      this.navIdx = idx;
      if (key === 'recent') {
        this.loadRecent();
      }
    })
  }

  @Builder
  NavBar() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column()
        .width(this.navW > 0 ? (this.navW - 8) / 3 : 0)
        .height(48)
        .borderRadius(24)
        .backgroundColor('#2E0A59F7')
        .offset({ x: this.navIdx * (this.navW > 0 ? (this.navW - 8) / 3 : 0) })
        .animation({ curve: SPRING_UI })

      Row() {
        this.NavItem(0, 'files', $r('sys.symbol.folder_fill'), $r('sys.symbol.folder'), '文件')
        this.NavItem(1, 'recent', $r('sys.symbol.play_circle_fill'), $r('sys.symbol.play_circle'), '最近')
        this.NavItem(2, 'about', $r('sys.symbol.info_circle_fill'), $r('sys.symbol.info_circle'), '关于')
      }
      .width('100%')
      .height(48)
    }
    .width('100%')
    .height(56)
    .padding(4)
    .borderRadius(28)
    .linearGradient({
      angle: 180,
      colors: [['#00FFFFFF', 0.0], ['#26FFFFFF', 0.45], ['#59FFFFFF', 1.0]]
    })
    .backdropBlur(18)
    .shadow({ radius: 14, color: '#0A000000', offsetX: 0, offsetY: 4 })
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const w: number = Number(newArea.width);
      if (Number.isFinite(w) && w > 0 && Math.abs(w - this.navW) > 0.5) {
        this.navW = w;
      }
    })
  }

  @Builder
  RecentRow(it: RecentItem) {
    Row() {
      Stack() {
        SymbolGlyph($r('sys.symbol.play_circle_fill')).fontSize(22).fontColor([BLUE])
      }
      .width(40)
      .height(40)
      .borderRadius(12)
      .backgroundColor('#0D0A59F7')
      .margin({ right: 12 })

      Column() {
        Text(it.name)
          .fontSize(15)
          .fontColor(TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .textAlign(TextAlign.Start)
        Row() {
          Text(`${this.fmtT(it.pos)} / ${this.fmtT(it.dur)}`)
            .fontSize(11)
            .fontColor(TEXT3)
          Text(' · ' + this.recentDirLabel(it.dir))
            .fontSize(11)
            .fontColor(TEXT3)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        .margin({ top: 2 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([TEXT3])
    }
    .width('100%')
    .height(64)
    .padding({ left: 12, right: 12 })
    .backgroundColor(CARD)
    .borderRadius(16)
    .onClick(() => {
      this.playRecent(it);
    })
  }

  @Builder
  RecentView() {
    Column() {
      Text('最近播放')
        .fontSize(24)
        .fontWeight(FontWeight.Bold)
        .fontColor(TEXT)
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 2 })
      Text('点一条继续上次的位置')
        .fontSize(12)
        .fontColor(TEXT3)
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 10 })

      if (this.recentLoading) {
        Column() {
          LoadingProgress().width(28).height(28).color(BLUE)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.recent.length === 0) {
        Column() {
          SymbolGlyph($r('sys.symbol.play_circle_fill')).fontSize(34).fontColor(['#C5CBD1'])
          Text('还没有播放记录').fontSize(13).fontColor(TEXT3).margin({ top: 12 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List({ space: 8 }) {
          ForEach(this.recent, (it: RecentItem) => {
            ListItem() {
              this.RecentRow(it)
            }
          }, (it: RecentItem) => `${it.dir}|${it.name}|${it.at}`)

          ListItem() {
            Column().width('100%').height(88)
          }
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .padding({ left: 12, right: 12 })
        .onDidScroll((off: number) => {
          this.onListScrollDelta(off);
        })
      }
    }
    .width('100%')
    .layoutWeight(1)
  }

  @Builder
  AboutView() {
    Column() {
      Text('关于')
        .fontSize(24)
        .fontWeight(FontWeight.Bold)
        .fontColor(TEXT)
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 10 })

      Row() {
        Image($r('app.media.app_icon'))
          .width(48)
          .height(48)
          .borderRadius(12)
          .draggable(false)
        Column() {
          Text(this.appVersion.length > 0 ? `Oplayer  v${this.appVersion}` : 'Oplayer')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor(TEXT)
          Text('HarmonyOS 网盘视频播放器，内置 OpenList')
            .fontSize(11)
            .fontColor(TEXT3)
            .margin({ top: 3 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .margin({ left: 12 })
      }
      .width('100%')
      .padding(14)
      .backgroundColor(CARD)
      .borderRadius(16)

      Column() {
        Row() {
          Text('设置').fontSize(15).fontColor(TEXT).layoutWeight(1)
          Text('服务、网页版、诊断导出').fontSize(12).fontColor(TEXT3).margin({ right: 6 })
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([TEXT3])
        }
        .width('100%')
        .height(52)
        .padding({ left: 14, right: 14 })
        .onClick(() => {
          this.onSettings();
        })

        Divider().color(LINE).margin({ left: 14, right: 14 })

        Row() {
          Text('服务地址').fontSize(15).fontColor(TEXT).layoutWeight(1)
          Text('127.0.0.1:5244').fontSize(13).fontColor(TEXT3)
        }
        .width('100%')
        .height(52)
        .padding({ left: 14, right: 14 })
      }
      .width('100%')
      .backgroundColor(CARD)
      .borderRadius(16)
      .margin({ top: 10 })

      Text('OpenList 服务仅监听本机回环地址。默认使用系统播放器硬解，系统无法解码的片源可切换到 mpv 兼容模式。')
        .fontSize(11)
        .fontColor(TEXT3)
        .width('100%')
        .padding({ left: 6, right: 6, top: 12 })
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: 12, right: 12 })
  }

  build() {
    Stack() {
      Column() {
        if (this.navTab === 'files') {
          this.Header()

          if (this.loading) {
            Column() {
              LoadingProgress().width(28).height(28).color(BLUE)
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
            .transition(TransitionEffect.OPACITY.animation({ curve: SPRING_UI }))
          } else if (this.err.length > 0) {
            Column() {
              SymbolGlyph($r('sys.symbol.exclamationmark_circle')).fontSize(30).fontColor(['#E84026'])
              Text(this.err).fontSize(13).fontColor(TEXT2).textAlign(TextAlign.Center).margin({ top: 12 })
              Text('重试').fontSize(14).fontColor(BLUE).margin({ top: 16 })
                .onClick(() => {
                  this.load(false);
                })
            }
            .width('100%')
            .layoutWeight(1)
            .padding(24)
            .justifyContent(FlexAlign.Center)
            .transition(TransitionEffect.OPACITY.animation({ curve: SPRING_UI }))
          } else {
            // Refresh 始终包裹列表与空目录态，下拉刷新期间不卸载 Refresh
            Refresh({ refreshing: $$this.refreshing }) {
              if (this.visibleCount === 0) {
                Scroll() {
                  Column() {
                    SymbolGlyph(this.kw.length > 0 ? $r('sys.symbol.magnifyingglass') : $r('sys.symbol.folder'))
                      .fontSize(34).fontColor(['#C5CBD1'])
                    Text(this.kw.length > 0 ? '没有匹配的文件' : '这个目录是空的（下拉刷新）')
                      .fontSize(13).fontColor(TEXT3).margin({ top: 12 })
                  }
                  .width('100%')
                  .height('100%')
                  .justifyContent(FlexAlign.Center)
                }
                .width('100%')
                .height('100%')
                .scrollBar(BarState.Off)
              } else {
                List({ space: 8 }) {
                  LazyForEach(this.dataSource, (it: FsItem) => {
                    ListItem() {
                      this.ItemRow(it)
                    }
                  }, (it: FsItem) => `${this.path}|${it.is_dir ? 'd' : 'f'}|${it.name}|${it.size}|${it.modified}`)

                  if (this.kw.length === 0 && this.allItems.length < this.totalItems) {
                    ListItem() {
                      Row() {
                        Text(`加载更多（已显示 ${this.allItems.length} / ${this.totalItems}）`)
                          .fontSize(13)
                          .fontColor(BLUE)
                      }
                      .width('100%')
                      .height(44)
                      .justifyContent(FlexAlign.Center)
                      .onClick(() => {
                        this.loadMore();
                      })
                    }
                  }

                  ListItem() {
                    Column().width('100%').height(88)
                  }
                }
                .width('100%')
                .height('100%')
                .cachedCount(12)
                .scrollBar(BarState.Off)
                .padding({ left: 12, right: 12 })
                .onDidScroll((off: number) => {
                  this.onListScrollDelta(off);
                })
              }
            }
            .width('100%')
            .layoutWeight(1)
            .onRefreshing(() => {
              this.load(true).then(() => {
                this.refreshing = false;
              }).catch(() => {
                this.refreshing = false;
              });
            })
            .transition(TransitionEffect.translate({ y: 8 })
              .combine(TransitionEffect.OPACITY)
              .animation({ curve: SPRING_UI }))
          }
        }

        if (this.navTab === 'recent') {
          this.RecentView()
        }

        if (this.navTab === 'about') {
          this.AboutView()
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor(BG)
      .padding({ top: this.safeTop, bottom: this.safeBottom })

      Column() {
        this.NavBar()
      }
      .width('100%')
      .padding({ left: 14, right: 14 })
      .position({ left: 0, right: 0, bottom: this.safeBottom + 14 })
      .translate({ y: this.navHidden ? 86 : 0 })
      .hitTestBehavior(this.navHidden ? HitTestMode.None : HitTestMode.Default)
      .animation({ curve: SPRING_FAST, duration: 200 })

      if (this.renameOpen) {
        Column() {
          Column() {
            Text('重命名').fontSize(18).fontWeight(FontWeight.Bold).fontColor(TEXT).width('100%')
            TextInput({ text: this.renameText })
              .fontSize(14)
              .height(44)
              .backgroundColor(BG)
              .borderRadius(12)
              .margin({ top: 16 })
              .onChange((v: string) => {
                this.renameText = v;
              })
            Row() {
              Button('取消')
                .fontSize(15)
                .height(40)
                .backgroundColor('#0D000000')
                .fontColor(TEXT)
                .borderRadius(20)
                .layoutWeight(1)
                .onClick(() => {
                  this.renameOpen = false;
                })
              Button('确定')
                .fontSize(15)
                .height(40)
                .backgroundColor(BLUE)
                .fontColor('#FFFFFF')
                .borderRadius(20)
                .layoutWeight(1)
                .margin({ left: 12 })
                .onClick(() => {
                  this.doRename();
                })
            }
            .width('100%')
            .margin({ top: 20 })
          }
          .width(300)
          .padding(20)
          .backgroundColor(CARD)
          .borderRadius(24)
          .transition(TransitionEffect.scale({ x: 0.92, y: 0.92 })
            .combine(TransitionEffect.OPACITY)
            .animation({ curve: SPRING_UI }))
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#66000000')
        .justifyContent(FlexAlign.Center)
        .transition(TransitionEffect.OPACITY.animation({ curve: SPRING_UI }))
      }
    }
    .width('100%')
    .height('100%')
  }
}
