// 使用上游自身的命名规则检查原生库，缺失或版本不匹配时禁止进入下载流程。
const fs = require('node:fs')
const path = require('node:path')
const { getNativeName } = require('./upstream/server/nodejs.js')
const library = path.join(__dirname, 'upstream', 'native', getNativeName(), 'better_sqlite3.node')

try {
  fs.accessSync(library, fs.constants.R_OK)
  if (!fs.statSync(library).isFile()) throw new Error('不是普通文件')
} catch (error) {
  console.error('原生库缺失或不可读，请重新安装 Any Listen:', library, error.message)
  process.exit(1)
}

// 上游在加载配置时打印完整密码。整条丢弃，避免多行密码泄漏到日志。
const log = console.log
console.log = (...args) => {
  if (typeof args[0] === 'string' && /^(Login Password:|Load config file env:[\s\S]*LOGIN_PWD:)/.test(args[0])) return
  log(...args)
}
require('./upstream/index.cjs')
