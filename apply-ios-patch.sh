#!/usr/bin/env bash
# LX Music Mobile iOS 硬改补丁
# 用法：在 fork 仓库根目录执行 bash apply-ios-patch.sh
# 作用：
#   1) 用 react-native-fs + pako 重写 src/utils/fs.ts，绕开只有 Android 实现的 react-native-file-system
#   2) 用 crypto-js 重写 crypto.ts，让网易云/QQ/酷狗搜索签名可用
#   3) 在 shim.js 注入 iOS 缺失的 5 个原生模块 stub
#   4) 安装 crypto-js（不写入 package.json）
set -euo pipefail

echo "[patch] 1/4 重写 src/utils/fs.ts ..."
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

echo "[patch] 2/4 重写 src/utils/nativeModules/crypto.ts ..."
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

// 保持 KEY_PREFIX 引用，避免 TS 报未使用
void KEY_PREFIX
CRYPTO_EOF

echo "[patch] 3/4 注入 iOS 原生模块 stub 到 shim.js ..."
cat > shim.js <<'SHIM_EOF'
global.Buffer = require('buffer').Buffer

// iOS 硬改：lx-music-mobile 上游不支持 iOS，native 层为空，此处注入等价 JS stub
if (require('react-native').Platform.OS === 'ios') {
  const { NativeModules, Dimensions } = require('react-native')
  const win = () => Dimensions.get('window')
  const noop = () => {}
  const asyncNoop = () => Promise.resolve()
  const emitter = {
    addListener: () => ({ remove: noop }),
    removeListeners: noop,
  }
  const stub = (extra) => Object.assign({}, emitter, extra)

  NativeModules.FileSystemModule = stub({
    getConstants: () => ({
      CacheDir: require('react-native-fs').CachesDirectoryPath,
      DocumentDir: require('react-native-fs').DocumentDirectoryPath,
      SDCardDir: require('react-native-fs').DocumentDirectoryPath,
      MainBundleDir: require('react-native-fs').MainBundlePath,
    }),
  })

  NativeModules.UtilsModule = stub({
    exitApp: noop,
    getSupportedAbis: async () => [],
    installApk: asyncNoop,
    screenkeepAwake: noop,
    screenUnkeepAwake: noop,
    getWIFIIPV4Address: async () => '',
    getDeviceName: async () => 'iPhone',
    isNotificationsEnabled: async () => true,
    openNotificationPermissionActivity: async () => true,
    shareText: asyncNoop,
    getSystemLocales: async () => 'zh-CN',
    getWindowSize: async () => ({ width: win().width, height: win().height }),
    listenWindowSizeChanged: noop,
    isIgnoringBatteryOptimization: async () => true,
    requestIgnoreBatteryOptimization: async () => true,
  })

  NativeModules.CacheModule = stub({
    getAppCacheSize: async () => 0,
    clearAppCache: asyncNoop,
  })

  NativeModules.UserApiModule = stub({
    loadScript: noop,
    sendAction: noop,
    destroy: noop,
  })

  NativeModules.LyricModule = stub({
    setSendLyricTextEvent: asyncNoop,
    showDesktopLyric: asyncNoop,
    hideDesktopLyric: asyncNoop,
    play: asyncNoop,
    pause: asyncNoop,
    setLyric: asyncNoop,
    setPlaybackRate: asyncNoop,
    toggleTranslation: asyncNoop,
    toggleRoma: asyncNoop,
    toggleLock: asyncNoop,
    setColor: asyncNoop,
    setAlpha: asyncNoop,
    setTextSize: asyncNoop,
    setShowToggleAnima: asyncNoop,
    setSingleLine: asyncNoop,
    setPosition: asyncNoop,
    setMaxLineNum: asyncNoop,
    setWidth: asyncNoop,
    setLyricTextPosition: asyncNoop,
    checkOverlayPermission: asyncNoop,
    openOverlayPermissionActivity: asyncNoop,
  })
}
SHIM_EOF

echo "[patch] 4/4 安装 crypto-js ..."
npm install crypto-js --no-save --no-audit --no-fund

echo "[patch] 完成。下一步：cd ios && pod install，然后 xcodebuild archive。"
