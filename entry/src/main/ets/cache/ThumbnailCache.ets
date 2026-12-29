import { fileIo as fs } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { AppConfig } from '../config/AppConfig';
import { APIClient } from '../net/APIClient';
import { sha256Hex } from '../common/Sha256';
import { LruCache } from './LruCache';

const MEMORY_COUNT_LIMIT: number = 100;
const MEMORY_BYTE_LIMIT: number = 50 * 1024 * 1024;

export class ThumbnailCache {
  private static instance: ThumbnailCache | null = null;
  private readonly directory: string;
  private generation: number = 0;
  private readonly pendingWrites: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  private readonly memory: LruCache<string, image.PixelMap> =
    new LruCache<string, image.PixelMap>(MEMORY_COUNT_LIMIT, MEMORY_BYTE_LIMIT);
  private readonly sessionLoaded: Set<string> = new Set<string>();

  constructor(cacheDir: string = '') {
    this.directory = `${cacheDir}/thumbnails`;
    if (cacheDir.length > 0) {
      try {
        fs.mkdirSync(this.directory, true);
      } catch (_) {
      }
    }
  }

  static getInstance(cacheDir: string = ''): ThumbnailCache {
    if (ThumbnailCache.instance === null ||
      (cacheDir.length > 0 && ThumbnailCache.instance.directory === '/thumbnails')) {
      ThumbnailCache.instance = new ThumbnailCache(cacheDir);
    }
    return ThumbnailCache.instance;
  }

  static canUseDisk(url: string, sessionLoaded: Set<string>): boolean {
    return sessionLoaded.has(url);
  }

  async load(url: string): Promise<image.PixelMap | null> {
    const token: number = this.generation;
    const client: APIClient = AppConfig.getInstance().getClient();
    const memoryValue: image.PixelMap | undefined = this.memory.get(url);
    if (memoryValue !== undefined) {
      this.sessionLoaded.add(url);
      return memoryValue;
    }
    if (ThumbnailCache.canUseDisk(url, this.sessionLoaded)) {
      while (this.pendingWrites.has(url)) {
        await this.pendingWrites.get(url);
        if (token !== this.generation) {
          return null;
        }
      }
      const diskValue: image.PixelMap | null = await this.loadDisk(url);
      if (diskValue !== null) {
        this.memory.set(url, diskValue, diskValue.getPixelBytesNumber());
        return diskValue;
      }
    }
    const response: ArrayBuffer | null = await client.downloadThumbnail(url);
    if (response === null || token !== this.generation) {
      return null;
    }
    try {
      const source: image.ImageSource = image.createImageSource(response);
      const pixelMap: image.PixelMap = await source.createPixelMap();
      if (token !== this.generation) { pixelMap.release(); return null; }
      this.memory.set(url, pixelMap, pixelMap.getPixelBytesNumber());
      this.sessionLoaded.add(url);
      this.queueWrite(url, response, token);
      return pixelMap;
    } catch (_) {
      return null;
    }
  }

  invalidateSession(): void {
    this.generation += 1;
    this.sessionLoaded.clear();
    this.memory.clear();
  }

  clearAll(): void {
    this.invalidateSession();
    this.listFiles().forEach((name: string): void => {
      try {
        fs.unlinkSync(`${this.directory}/${name}`);
      } catch (_) {
      }
    });
  }

  sizeBytes(): number {
    let diskBytes: number = 0;
    this.listFiles().forEach((name: string): void => {
      try {
        diskBytes += fs.statSync(`${this.directory}/${name}`).size;
      } catch (_) {
      }
    });
    return this.memory.sizeBytes() + diskBytes;
  }

  private pathFor(url: string): string {
    return `${this.directory}/${sha256Hex(url)}.jpg`;
  }

  private async loadDisk(url: string): Promise<image.PixelMap | null> {
    const buffer: ArrayBuffer | null = this.readBuffer(this.pathFor(url));
    if (buffer === null) {
      return null;
    }
    try {
      return await image.createImageSource(buffer).createPixelMap();
    } catch (_) {
      return null;
    }
  }

  private readBuffer(path: string): ArrayBuffer | null {
    let file: fs.File | null = null;
    try {
      file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      const size: number = fs.statSync(file.fd).size;
      const buffer: ArrayBuffer = new ArrayBuffer(size);
      fs.readSync(file.fd, buffer);
      return buffer;
    } catch (_) {
      return null;
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (_) {
        }
      }
    }
  }

  private queueWrite(url: string, buffer: ArrayBuffer, token: number): void {
    // 同一 URL 串行写入，避免旧请求覆盖刷新后的缩略图。
    const previous: Promise<void> = this.pendingWrites.get(url) ?? Promise.resolve();
    const task: Promise<void> = previous.then((): Promise<void> =>
      this.writeBuffer(this.pathFor(url), buffer, token)).catch((): void => {});
    this.pendingWrites.set(url, task);
    task.then((): void => {
      if (this.pendingWrites.get(url) === task) {
        this.pendingWrites.delete(url);
      }
    });
  }

  private async writeBuffer(path: string, buffer: ArrayBuffer, token: number): Promise<void> {
    if (token !== this.generation) {
      return;
    }
    const file: fs.File = await fs.open(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      if (token !== this.generation) {
        // clearAll 可能在 open 完成前已清空目录。
        await fs.unlink(path);
        return;
      }
      await fs.write(file.fd, buffer);
    } finally {
      await fs.close(file);
    }
  }

  private listFiles(): string[] {
    if (this.directory.length === '/thumbnails'.length) {
      return [];
    }
    try {
      return fs.listFileSync(this.directory);
    } catch (_) {
      return [];
    }
  }
}
