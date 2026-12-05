#!/usr/bin/env bash
# LX Music Mobile iOS 硬改补丁 v2
# 用法：在 fork 仓库根目录执行 bash apply-ios-patch.sh
# 作用：
#   1) 用 react-native-fs + pako 重写 src/utils/fs.ts，绕开只有 Android 实现的 react-native-file-system
#   2) 用 crypto-js 重写 crypto.ts，让网易云/QQ/酷狗搜索签名可用
#   3) 把缺失的 Android 原生模块封装改为纯 JS stub（关键：不再写 NativeModules，Hermes/iOS 禁止 set）
#   4) shim.js 只保留 Buffer 注入
#   5) 安装 crypto-js（不写入 package.json）
set -euo pipefail

echo "[patch] 1/5 重写 src/utils/fs.ts ..."
cat > src/utils/fs.ts <<'FS_EOF'
import RNFS from 'react-native-fs'
import pako from 'pako'

export type Encoding = 'base64' | 'utf8'
export type HashAlgorithm = 'md5' | 'sha1' | 'sha224' | 'sha256' | 'sha384' | 'sha512'
export interface FileType {
  name: string
  path: string
  isDirectory: boolean
  isFile: boolean
  lastModified: number
  canRead: boolean
  data: string
  mimeType: string
  size: number
}
export interface OpenDocumentOptions {
  mimeTypes?: string[]
  extTypes?: string[]
  multi?: boolean
  toPath?: string
  encoding?: Encoding
}

export const extname = (name: string) => name.lastIndexOf('.') > 0 ? name.substring(name.lastIndexOf('.') + 1) : ''

export const temporaryDirectoryPath = RNFS.CachesDirectoryPath
export const externalStorageDirectoryPath = RNFS.DocumentDirectoryPath // iOS 无外置卡
export const privateStorageDirectoryPath = RNFS.DocumentDirectoryPath

export const getExternalStoragePaths = async(_is_removable?: boolean): Promise<string[]> => []

// Android Scoped Storage 在 iOS 无对应能力，返回空值避免崩溃
export const selectManagedFolder = async(_isPersist: boolean = false): Promise<FileType | null> => null
export const selectFile = async(_options: OpenDocumentOptions): Promise<FileType | null> => null
export const removeManagedFolder = async(_path: string): Promise<void> => {}
export const getManagedFolders = async(): Promise<string[]> => []
export const getPersistedUriList = async(): Promise<string[]> => []

const toFileType = (item: RNFS.ReadDirItem): FileType => ({
  name: item.name,
  path: item.path,
  isDirectory: item.isDirectory(),
  isFile: item.isFile(),
  lastModified: item.mtime ? new Date(item.mtime).getTime() : 0,
  canRead: true,
  data: '',
  mimeType: '',
  size: item.size ?? 0,
})

export const readDir = async(path: string): Promise<FileType[]> => {
  const items = await RNFS.readDir(path)
  return items.map(toFileType)
}

export const unlink = async(path: string) => RNFS.unlink(path)
export const mkdir = async(path: string) => RNFS.mkdir(path)
export const stat = async(path: string) => RNFS.stat(path)

const normalizeHash = (algorithm: HashAlgorithm) => {
  switch (algorithm) {
    case 'sha224': return 'sha256' as const
    case 'sha384': return 'sha512' as const
    default: return algorithm as 'md5' | 'sha1' | 'sha256' | 'sha512'
  }
}
export const hash = async(path: string, algorithm: HashAlgorithm = 'md5') => RNFS.hash(path, normalizeHash(algorithm))

export const readFile = async(path: string, encoding: Encoding = 'utf8') => RNFS.readFile(path, encoding)

export const moveFile = async(fromPath: string, toPath: string) => RNFS.moveFile(fromPath, toPath)

// gzip 用 pako 实现，base64 作为字符串载体（与 Android 原生实现格式不同，仅保证 iOS 自洽）
const bufToBase64 = (bytes: Uint8Array) => Buffer.from(bytes).toString('base64')
const base64ToBuf = (str: string) => new Uint8Array(Buffer.from(str, 'base64'))

export const gzipFile = async(fromPath: string, toPath: string) => {
  const raw = await RNFS.readFile(fromPath, 'utf8')
  const gz = pako.gzip(raw)
  await RNFS.writeFile(toPath, bufToBase64(gz), 'base64')
}
export const unGzipFile = async(fromPath: string, toPath: string) => {
  const b64 = await RNFS.readFile(fromPath, 'base64')
  const raw = pako.ungzip(base64ToBuf(b64))
  await RNFS.writeFile(toPath, Buffer.from(raw).toString('utf8'), 'utf8')
}
export const gzipString = async(data: string, _encoding: Encoding = 'utf8') => bufToBase64(pako.gzip(data))
export const unGzipString = async(data: string, _encoding: Encoding = 'utf8') => Buffer.from(pako.ungzip(base64ToBuf(data))).toString('utf8')

export const existsFile = async(path: string) => RNFS.exists(path)

export const rename = async(path: string, name: string) => {
  const dir = path.substring(0, path.lastIndexOf('/'))
  await RNFS.moveFile(path, `${dir}/${name}`)
}

export const writeFile = async(path: string, data: string, encoding: Encoding = 'utf8') => RNFS.writeFile(path, data, encoding)
export const appendFile = async(path: string, data: string, encoding: Encoding = 'utf8') => RNFS.appendFile(path, data, encoding)

export const downloadFile = (url: string, path: string, options: Omit<RNFS.DownloadFileOptions, 'fromUrl' | 'toFile'> = {}) => {
  if (!options.headers) {
    options.headers = {
      'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148',
    }
  }
  return RNFS.downloadFile({ fromUrl: url, toFile: path, ...options })
}
export const stopDownload = (jobId: number) => RNFS.stopDownload(jobId)
FS_EOF

echo "[patch] 2/5 重写 src/utils/nativeModules/crypto.ts ..."
cat > src/utils/nativeModules/crypto.ts <<'CRYPTO_EOF'
import CryptoJS from 'crypto-js'

enum KEY_PREFIX {
  publicKeyStart = '-----BEGIN PUBLIC KEY-----',
  publicKeyEnd = '-----END PUBLIC KEY-----',
  privateKeyStart = '-----BEGIN PRIVATE KEY-----',
  privateKeyEnd = '-----END PRIVATE KEY-----',
}

export enum RSA_PADDING {
  OAEPWithSHA1AndMGF1Padding = 'RSA/ECB/OAEPWithSHA1AndMGF1Padding',
  NoPadding = 'RSA/ECB/NoPadding',
}
export enum AES_MODE {
  CBC_128_PKCS7Padding = 'AES/CBC/PKCS7Padding',
  ECB_128_NoPadding = 'AES',
}

const parseUtf8 = (s: string) => CryptoJS.enc.Utf8.parse(s)
const hex = (w: CryptoJS.lib.WordArray) => w.toString(CryptoJS.enc.Hex)

const doAes = (text: string, key: string, vi: string, mode: AES_MODE, encrypt: boolean) => {
  const isECB = mode === AES_MODE.ECB_128_NoPadding
  const cfg: any = {
    mode: isECB ? CryptoJS.mode.ECB : CryptoJS.mode.CBC,
    padding: isECB ? CryptoJS.pad.NoPadding : CryptoJS.pad.Pkcs7,
  }
  if (!isECB) cfg.iv = parseUtf8(vi)
  const cipherKey = parseUtf8(key)
  if (encrypt) return hex(CryptoJS.AES.encrypt(parseUtf8(text), cipherKey, cfg).ciphertext)
  return CryptoJS.AES.decrypt(hex(parseUtf8(text)), cipherKey, cfg).toString(CryptoJS.enc.Utf8)
}

// RSA 仅用于云同步插件，iOS 无原生实现，返回空串避免崩溃（同步功能不可用）
export const generateRsaKey = async() => ({ publicKey: '', privateKey: '' })
export const rsaEncrypt = async(text: string, _key: string, _padding: RSA_PADDING) => text
export const rsaDecrypt = async(text: string, _key: string, _padding: RSA_PADDING) => text
export const rsaEncryptSync = (text: string, _key: string, _padding: RSA_PADDING) => text
export const rsaDecryptSync = (text: string, _key: string, _padding: RSA_PADDING) => text

export const aesEncrypt = async(text: string, key: string, vi: string, mode: AES_MODE) => doAes(text, key, vi, mode, true)
export const aesDecrypt = async(text: string, key: string, vi: string, mode: AES_MODE) => doAes(text, key, vi, mode, false)
export const aesEncryptSync = (text: string, key: string, vi: string, mode: AES_MODE) => doAes(text, key, vi, mode, true)
export const aesDecryptSync = (text: string, key: string, vi: string, mode: AES_MODE) => doAes(text, key, vi, mode, false)

export const hashSHA1 = async(text: any) => CryptoJS.SHA1(String(text)).toString(CryptoJS.enc.Hex)

void KEY_PREFIX
CRYPTO_EOF

echo "[patch] 3/5 生成 iOS 原生模块 JS stub 工厂 ..."
cat > src/utils/nativeModules/iosStub.ts <<'STUB_EOF'
import { Dimensions } from 'react-native'

export const noop = () => {}
export const asyncNoop = async() => undefined
export const asyncValue = <T>(value: T) => async(): Promise<T> => value

const getWindowSize = async(): Promise<{ width: number, height: number }> => {
  const { width, height } = Dimensions.get('window')
  return { width, height }
}

// 关键：返回普通 JS 对象，不要写 NativeModules.xxx。
// Hermes + iOS 的 NativeModules 是 HostObject，禁止 put 新属性。
export const createIosStub = (extra: Record<string, any> = {}) => ({
  addListener: (_eventType: string) => ({ remove: noop }),
  removeListeners: (_count: number) => {},
  getConstants: () => ({}),
  getWindowSize,
  ...extra,
})
STUB_EOF

echo "[patch] 4/5 替换缺失原生模块的封装（不再写 NativeModules） ..."
python3 - <<'PY_EOF'
from pathlib import Path

def replace(path, old, new):
    p = Path(path)
    s = p.read_text()
    if old not in s:
        raise SystemExit(f'[patch] 未找到待替换片段: {path}')
    p.write_text(s.replace(old, new, 1))

replace(
    'src/utils/nativeModules/cache.ts',
    "import { NativeModules } from 'react-native'\n\nconst { CacheModule } = NativeModules\n",
    "import { createIosStub, asyncNoop, asyncValue } from './iosStub'\n\n"
    "const CacheModule = createIosStub({\n"
    "  getAppCacheSize: asyncValue(0),\n"
    "  clearAppCache: asyncNoop,\n"
    "})\n",
)

replace(
    'src/utils/nativeModules/utils.ts',
    "import { AppState, NativeEventEmitter, NativeModules } from 'react-native'\n\nconst { UtilsModule } = NativeModules\n",
    "import { AppState, NativeEventEmitter } from 'react-native'\n"
    "import { createIosStub, asyncNoop, asyncValue, noop } from './iosStub'\n\n"
    "const UtilsModule = createIosStub({\n"
    "  exitApp: noop,\n"
    "  getSupportedAbis: asyncValue([] as string[]),\n"
    "  installApk: asyncNoop,\n"
    "  screenkeepAwake: noop,\n"
    "  screenUnkeepAwake: noop,\n"
    "  getWIFIIPV4Address: asyncValue(''),\n"
    "  getDeviceName: asyncValue('iPhone'),\n"
    "  isNotificationsEnabled: asyncValue(true),\n"
    "  openNotificationPermissionActivity: asyncValue(true),\n"
    "  shareText: asyncNoop,\n"
    "  getSystemLocales: asyncValue('zh-CN'),\n"
    "  listenWindowSizeChanged: noop,\n"
    "  isIgnoringBatteryOptimization: asyncValue(true),\n"
    "  requestIgnoreBatteryOptimization: asyncValue(true),\n"
    "})\n",
)

replace(
    'src/utils/nativeModules/userApi.ts',
    "import { NativeEventEmitter, NativeModules } from 'react-native'\n\nconst { UserApiModule } = NativeModules\n",
    "import { NativeEventEmitter } from 'react-native'\n"
    "import { createIosStub, noop } from './iosStub'\n\n"
    "const UserApiModule = createIosStub({\n"
    "  loadScript: noop,\n"
    "  sendAction: noop,\n"
    "  destroy: noop,\n"
    "})\n",
)

replace(
    'src/utils/nativeModules/lyricDesktop.ts',
    "import { NativeModules, NativeEventEmitter } from 'react-native'\n\nconst { LyricModule } = NativeModules\n",
    "import { NativeEventEmitter } from 'react-native'\n"
    "import { createIosStub, asyncNoop } from './iosStub'\n\n"
    "const LyricModule = createIosStub({\n"
    "  setSendLyricTextEvent: asyncNoop,\n"
    "  showDesktopLyric: asyncNoop,\n"
    "  hideDesktopLyric: asyncNoop,\n"
    "  play: asyncNoop,\n"
    "  pause: asyncNoop,\n"
    "  setLyric: asyncNoop,\n"
    "  setPlaybackRate: asyncNoop,\n"
    "  toggleTranslation: asyncNoop,\n"
    "  toggleRoma: asyncNoop,\n"
    "  toggleLock: asyncNoop,\n"
    "  setColor: asyncNoop,\n"
    "  setAlpha: asyncNoop,\n"
    "  setTextSize: asyncNoop,\n"
    "  setShowToggleAnima: asyncNoop,\n"
    "  setSingleLine: asyncNoop,\n"
    "  setPosition: asyncNoop,\n"
    "  setMaxLineNum: asyncNoop,\n"
    "  setWidth: asyncNoop,\n"
    "  setLyricTextPosition: asyncNoop,\n"
    "  checkOverlayPermission: asyncNoop,\n"
    "  openOverlayPermissionActivity: asyncNoop,\n"
    "})\n",
)
PY_EOF

echo '[patch] 原生模块封装已改为 JS stub'

echo "[patch] 5/5 简化 shim.js 并安装 crypto-js ..."
cat > shim.js <<'SHIM_EOF'
global.Buffer = require('buffer').Buffer
SHIM_EOF
npm install crypto-js --no-save --no-audit --no-fund

echo "[patch] 完成。下一步：cd ios && pod install，然后 xcodebuild archive。"
