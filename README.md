# BrewStack
基于 Homebrew 的本地数据库与PHP建站环境管理面板 (Homebrew-native local database &amp; web stack manager for macOS)

## DB Brew Server

macOS 13+ 原生本地开发工具。SwiftUI，无第三方 Swift 依赖。服务由本机 Homebrew 按需提供。

[数据库](Preview/Databases-Dark.png) · [HTTP 服务](Preview/HTTP-Dark.png) · [PHP 管理器](Preview/PHP-Dark.png) · [站点设置](Preview/HTTP-Editor-Dark.png) · [版本搜索](Preview/Versions-Dark.png)

## 关闭窗口与退出

- 点击主窗口左上角红色关闭按钮或按 `⌘W`，窗口关闭，Dock 中的运行图标隐藏。顶部菜单栏的数据库图标保留，数据库、Nginx 和 PHP 服务继续运行。最小化主窗口或关闭设置窗口时，Dock 图标保留。
- 点击顶部菜单栏的数据库图标，选择「打开 DB Brew Server」即可恢复窗口和 Dock 图标。已有窗口会前置，最小化的窗口会还原。也可以直接在菜单栏启停服务。
- 选择菜单栏的「退出」或按 `⌘Q` 会先等待进行中的域名同步，停止本应用管理的服务，再退出应用。安装或切换服务期间请等待当前操作完成。

## 异常退出后重启

从 0.1.18 起，应用为每个由它启动的服务进程配一个轻量的 `DBBrewGuard`。监护程序使用当前登录用户的权限，无需额外授权。关闭主窗口不影响服务。应用崩溃或被强制退出时，监护程序会请求自己的服务正常停止，等待进程结束后自行退出。

重新打开应用后，点击需要的服务的「启动」即可。如果先前的服务还在收尾，应用会等待服务锁释放，最多 30 秒。超时会提示稍后重试。应用不会按旧 PID 文件、进程名或端口结束其他程序。旧版本已经启动的进程没有监护程序，升级前请用旧版菜单栏的「退出」完成停服。

Memcached 停服会清空内存缓存。监护程序不能替代数据库备份，同时强杀监护程序和服务、断电、磁盘损坏或初始化中断等情况仍需按对应数据库的恢复流程处理。

## 本机 Homebrew

应用优先使用本机已安装的兼容版本，也会检查 Cellar 中没有链接到命令行的版本。启动服务直接使用对应版本的可执行文件。刷新只重新检测，应用不再初始化或更新另一套 Homebrew。

- 仅在确认安装后下载。安装子进程关闭自动更新、升级和清理，保留已有包与链接。主程序用 `--skip-link` 安装，Homebrew 仍会为新软件创建自己的 `opt` 链接。若同名程序、旧名称或别名存在冲突，应用会停止安装。
- 当官方安装计划需要更新已有工具时，受支持的版本可用本机 Brew 的 `dbbrew/local` 配方，按官方摘要核对源码或原厂归档，复用现有库，使用单独的包名。无需修改 shell 配置。旧系统可能需要 Xcode 命令行工具及额外编译时间和磁盘空间。详见 [Homebrew 支持范围](https://docs.brew.sh/Support-Tiers#tier-3)。
- 兼容构建按本地开发需求选取功能。Redis 包含服务与客户端，PostgreSQL 使用 libc 排序规则且没有 readline，PHP 提供 CLI、FPM 和常用扩展。Intel 上的 MongoDB 仅包含服务端。旧 macOS 的 MongoDB 9.0.9 兼容包使用已安装的 LLVM 运行库并在本地签名。
- 0.1.6 的服务配置和数据目录会保留。应用不再访问其独立 Brew 目录，也不会主动清理旧安装。升级数据库之前请备份数据。

## 设置

在屏幕顶部选择「DB Brew Server → 设置…」，或按 `⌘,` 打开[设置窗口](Preview/Settings-Dark.png)。点击「保存」后生效，取消会放弃本次修改。

- **外观与语言** 默认跟随系统，可单独选择浅色、深色，以及中文或 English。应用内的标签、操作和提示会切换语言。macOS 提供的系统菜单和 Homebrew 原始日志保留各自的语言。[英文预览](Preview/Settings-English.png)
- **镜像源** 默认沿用 Homebrew 配置。内置清华、中科大、北外、南大、浙大、哈工大、上海交大、腾讯云和教育网。点「+」可[添加自定义镜像](Preview/Mirror-Dark.png)，填写名称和 Bottles 地址。API 留空会在该地址后追加 `/api`。请优先选择可信的 HTTPS 地址。
- **[连通性检测](Preview/Mirrors-Dark.png)** 打开设置、修改代理或点击刷新时，按当前代理设置分别读取 Homebrew API 和一个对应本机架构的 mkcert 安装包的前 128 字节。两项均通过的源按耗时从低到高排在前面。检测不会改动选中的源。显示的耗时只代表这两项探测，特定软件的版本和源码是否齐全取决于镜像同步情况。
- **代理** 默认关闭。关闭时清除 Brew 子进程继承的 HTTP、HTTPS 和 ALL_PROXY 变量，应用的版本查询也使用直连。开启后可选 HTTP、HTTPS 或 SOCKS5，并填写 IPv4 或 IPv6 地址及端口。应用在版本查询、PECL 在线目录和下载、Brew 安装及重试时使用[代理设置](https://docs.brew.sh/Manpage#using-homebrew-behind-a-proxy)。镜像不替换 Git 仓库地址。已开始的操作沿用原网络配置。
- 设置单独保存在 `~/Library/Application Support/DBBrewServer/settings.json`。应用不会把网络设置写入 shell 或全局 Git 配置，也不会将这些设置注入启动的服务。

## 本机站点授权

- 初次打开应用时，选择「授权」并在系统窗口确认。已使用 0.1.10 的用户需为新增的 hosts 权限重新确认一次。可在[设置 → 本机站点](Preview/Settings-Dark.png)中查看状态、修复或撤销。
- 站点助手只接受指定账户和已授权应用签名的请求。它能为 Nginx 提供 127.0.0.1 的 80、443 监听套接字，并在 `/etc/hosts` 的 `db-brew-server:hosts` 管理区写入指向 127.0.0.1 的域名。它不接受自定义 IP、文件路径、整份 hosts 内容或可执行命令。应用不保存管理员密码。
- 确认授权后立即同步现有站点。之后打开应用，新增、重命名或删除站点，以及启动或重启 HTTP 服务时自动同步。只停止服务会保留解析。多个服务共用域名时，删除最后一个引用才会移除映射。手动映射冲突、管理区损坏或文件同时被修改时停止写入。
- 授权在同一版本重开时复用。应用签名变化或系统禁用后台项目时可能需重新授权。撤销会移除系统助手，保留已写入的记录。如需同时清理域名，请先删除相应站点并确认同步成功，再撤销授权。HTTPS 证书信任独立于端口与域名授权。
- 系统文件为 `/Library/PrivilegedHelperTools/com.coderyee.DBBrewServer.PortHelper` 和 `/Library/LaunchDaemons/com.coderyee.DBBrewServer.PortHelper.plist`。未打包的调试版不包含签名助手。

## 使用

1. 在「数据库」选择数据库、版本、端口和数据目录。可只保存，也可确认后交给 Brew 安装。点击 ▶ 启动。
2. 在「PHP 管理器」点「安装 PHP」，搜索版本或粘贴 [PHP 官网源码包链接](Preview/PHP-Source.png)，核对版本后确认安装。本机已有的版本会直接列出。安装本身不会启动 PHP 或占用端口。
3. 在「HTTP 服务」添加 Nginx，填写站点域名和目录，选择静态、PHP 或反向代理。PHP 站点直接选择版本，缺少时可从这里安装，完成后自动选中。同一 HTTP 服务可绑定多个域名，各自选择不同的版本。
4. 「域名」只填主机名，例如 `localhost`、`hello` 或 `localhost.php`。HTTP 端口为 80 时，启动后分别访问 `http://localhost/`、`http://hello/` 或 `http://localhost.php/`。使用其他端口时在网址中写明，例如 `http://hello:8080/`。

   `localhost` 使用系统自带的解析，应用保留原有的 IPv4 和 IPv6 记录。`hello` 等自定义名称需要授权同步到 hosts，可在「HTTP 服务」右上角选择「同步 hosts」重试。启用 HTTPS 需要 mkcert 和受信任的本地证书。

5. 启动 HTTP 服务后，应用按需在本机回环地址分配空闲端口。使用同一 PHP 安装目录的站点共享后台进程，最后一个使用该版本的站点停止时自动回收。静态站点和反向代理不会创建 PHP 进程。可在运行中单独编辑或移除站点。修改 Nginx 版本和监听端口需先停止该 HTTP 服务。退出应用会停止本应用启动的服务。
6. 旧版站点通过原有 PHP 记录解析版本。原记录保留在工作区中，不再单独展示、占用端口或触发无关依赖检查。

## 数据库配置和账户

在「数据库」点目标行的「…」。[编辑配置](Preview/Database-Config-Dark.png)和[账户与密码](Preview/Database-Account-Dark.png)在运行时也可以打开。保存配置时只重启当前运行中的数据库。如果新配置导致启动失败，应用会恢复旧文件并尝试重新启动。停止状态下保存后仍保持停止，部分取值需要下次启动才能由数据库验证。

| 数据库 | 可编辑的文件 | 账户与密码 |
| --- | --- | --- |
| MySQL、MariaDB | `my.cnf` | 默认管理员为 `root`。可修改本机管理员名称及重置密码。 |
| PostgreSQL | `postgresql.conf` | 默认管理员为 `postgres`。设置密码后，本机 TCP 连接使用 [SCRAM 认证](https://www.postgresql.org/docs/current/auth-pg-hba-conf.html)，其他角色也需要有效的 SCRAM 密码。 |
| Redis | `redis.conf` | 默认无认证，可切换到[仅密码](Preview/Redis-Password.png)。Redis 6 及以上还可选择[账户和密码](Preview/Redis-Account-Dark.png)。命名账户模式会关闭 `default` 账户。 |
| MongoDB | `mongod.conf` | 在 [admin 认证库](Preview/MongoDB-Account-Dark.png)启用认证。首次创建管理员后，改名、改密、关闭及重新启用认证均需验证当前密码。关闭认证保留管理员，重新启用时可沿用密码。 |
| Memcached | 无独立配置文件 | 通过「编辑」修改端口和容量。[账户与密码](Preview/Memcached-Account.png)支持 ASCII 认证，客户端需要支持该协议。重启会清空缓存。 |

- 在配置编辑器中点「可用选项」查看支持的参数，`⌘S` 保存。「恢复默认」只修改编辑区，保存后才写入。不同服务使用各自的配置文件。端口、路径、监听及账户由应用管理。Redis 编辑器不支持直接切换 AOF 或禁用所有快照。
- 通过「账户与密码」管理该行的本机管理员。可直接输入两遍新密码，也可点「重置密码」生成 24 位随机密码。复制并妥善保存后再点「保存」。账户名右侧的复位按钮恢复默认名称。改名或改密后，记得更新项目的连接参数。
- SQL 管理操作仅适用于本应用初始化的目录，可在停止数据库后重设密码，无需旧密码。运行中会自动停启当前数据库。首次设置可能初始化空目录，MongoDB 需要临时启动本地服务。若无法安全启用 MongoDB 认证，应用会让该服务保持停止。
- 账户设置保存在数据目录中。再次使用同一目录时会保留认证设置。请备份包含隐藏文件的完整目录。设置过认证的目录需要使用 0.1.16 或更高版本打开，防止旧应用忽略访问控制。
- 应用不会将数据库密码写入工作区 JSON。Redis 6 及以上使用 [ACL 的 SHA-256 摘要](https://redis.io/docs/latest/operate/oss_and_stack/management/security/acl/)。旧版 Redis 需要可还原的口令文件，[Memcached 文本认证](https://github.com/memcached/memcached/blob/master/doc/protocol.txt)需要明文凭据文件。两者仅限本机当前用户读写（`0600`），请保护好目录和备份。启用密码不会加密本机网络传输。

## 从 PHP 官网安装指定版本

在「PHP 管理器 → 安装 PHP」的搜索框粘贴 [PHP 7.4.33 源码包](https://www.php.net/distributions/php-7.4.33.tar.gz)的直链，或直接输入 `7.4.33`。在站点编辑器内安装后，应用会自动选中该版本。已有站点保持各自的 PHP 设置。

- 链接仅接受 `https://www.php.net/distributions/` 或 `https://php.net/distributions/` 下 PHP 7.4.33 和 PHP 8.x 正式补丁版的 `.tar.gz`、`.tar.xz`、`.tar.bz2` 源码包。应用按完整文件名核对 [PHP 官方校验值](https://www.php.net/releases/index.php?json&version=7.4.33)，找不到匹配的 SHA-256 时停止。可编译性取决于具体版本和本机工具链。
- 已有同版本时直接复用。确认安装后，Homebrew 通过本机 `dbbrew/local` 配方按需下载、校验和编译，保留现有版本和软链接。下载链接和站点保存的版本分开处理，站点只记录版本。应用包不含 PHP 源码或可执行文件。
- [PHP 7.4 已停止维护](https://www.php.net/eol.php)，仅建议用于本地旧项目。编译需要 Xcode 命令行工具、本机 Homebrew 的 `openssl@3` 和 `pkgconf`。[上游原版要求 OpenSSL 低于 3](https://www.php.net/manual/en/openssl.requirements.php)。本机编译采用 [php-build 的兼容处理](https://github.com/php-build/php-build/blob/master/share/php-build/patches/php-8.0-support-openssl-3.patch)，跳过已移除的 `OPENSSL_SSLV23_PADDING` 常量。缺少适用库时会提示，不会切换默认 OpenSSL。

## PHP 扩展、配置与命令行

在「PHP 管理器」找到要使用的版本。网站和从该行打开的终端使用同一份配置。

- **扩展** 打开[在线安装](Preview/PHP-Extensions-Dark.png)，搜索包名并选择发行版。目录来自 [PECL](https://pecl.php.net/packages.php)，按包作者声明的 PHP 版本范围筛选。若需额外功能，可展开「编译选项」，用空格分隔多个参数，如 `--enable-redis-igbinary --enable-redis-zstd`。
- **安装依赖** 查看前置 PHP 扩展和 Homebrew 库的复用、启用、安装计划。点击「确认安装」才下载源码和补齐缺项。安装前会再次核对计划。若必须替换本机已有的版本或链接，且没有验证过的兼容配方，应用会停止。详见 [PECL 依赖清单](PECL依赖清单.md)。
- **重新安装** 安装成功后，「安装」按钮立即置灰。切换扩展或版本，或重新点击当前扩展或版本，依赖检查通过后即可再次安装。
- **Swoole** 在 PHP 8.5.12 上可直接选择 6.3.2 安装。Swoole 5 和 6 优先复用已安装的 Brotli，缺少时默认关闭该可选功能。必须使用 Brotli 时请填写 `--enable-brotli` 并检查依赖计划。
- **Imagick** 优先复用本机 ImageMagick。若常规安装要求升级已有依赖且已安装 pkgconf，应用会提议单独编译 ImageMagick 7，支持 JPEG、PNG、WebP 和 GIF。需要 HEIC 或 TIFF 时，请用 `--with-imagick=/安装前缀` 指定支持相应格式的完整版本。
- **PHP 自带扩展** 通过本应用源码配方新编译的 PHP 默认启用 `shmop`、`sysvsem`、`sysvshm`、`sysvmsg`、`calendar`、`ftp`、`soap` 和 `bz2`。已有 PHP 7.4.33 和 PHP 8 正式版可在「管理扩展 → 已安装 → 补装扩展」中选单项或全部缺失项。只在确认后读取 Homebrew 缓存或从 php.net 下载对应版本源码，校验 SHA-256 后编译为共享模块。已加载或已手动停用的受管模块会跳过。需要 Xcode 命令行工具、autoconf 和 pkgconf，FTP 还需匹配的 OpenSSL。
- **memcached 扩展** 默认保留 SASL 认证。若已安装编译工具，且 macOS SDK 能提供 zlib 和 SASL，通常只需补装 `libmemcached`。无需手动填写编译选项。
- **已安装** 可启用、停用由本应用安装的扩展。PHP 内置模块和从其他配置加载的模块只显示状态。升级受管理的扩展时，在「在线安装」选择新版本，验证通过后替换原有加载指令。
- **php.ini** 打开[配置编辑器](Preview/PHP-Ini-Dark.png)，通过 ⌘F 查找，点击「保存」或按 ⌘S 应用修改。文件夹图标在 Finder 中定位这份文件。请从编辑器保存，以便触发检查和自动重启。
- **… → 启动命令行** 打开仅当前会话生效的 zsh。使用 `php -v`、`php --ini` 和 `php -m` 确认版本、加载文件及扩展。会话优先使用该版本的工具，不修改系统 PHP、Homebrew 的默认链接或 shell 配置文件。
- **… → 打开安装目录** 在 Finder 中查看所选版本的安装文件。
- **… → 卸载** 仅当能确认该版本由本应用安装，且没有 HTTP 站点引用或 PHP 后台进程占用时显示。已停止的服务和已停用的站点也会保留引用。要卸载，请先为这些站点更换 PHP 版本或取消 PHP 设置。

确认卸载后，应用通过 Homebrew 移除选定版本，再清理它的专用 `php.ini`、扩展、运行文件、本地配方和空的 `dbbrew-php@版本号` 目录。请提前备份需要的配置。站点文件、其他 PHP 版本和共享依赖会保留。Homebrew 卸载失败或安装目录仍在时，应用会保留配置和扩展。

各版本首次使用时，在 `~/Library/Application Support/DBBrewServer/PHP/<安装包>/<版本>/` 下创建专用的 `php.ini`。若该 PHP 的默认配置目录已有 `php.ini`，复制为初始配置，否则生成带注释的模板。保留该版本默认的额外 ini 扫描目录。扩展保存在同目录的 `Extensions`，编译记录见 `extensions.log`。

应用用所选版本的 [phpize 和 php-config](https://www.php.net/manual/en/install.pecl.phpize.php) 编译，按模块类型写入 `extension` 或 `zend_extension`。通过 CLI 和 PHP-FPM 检查后才切换配置，仅重启该版本正在运行的 PHP 进程。Nginx 和其他 PHP 版本继续运行。空闲版本下次启动时生效。扩展安装失败保留原配置，已由 Homebrew 补齐的依赖会留在本机。

扩展运行的是第三方原生代码，请仅安装可信的包。PECL 对部分旧发行版只声明最低 PHP 版本。平台限制、未声明的原生库或源码不兼容仍可能导致构建失败，此时请查看安装日志。没有对应 Homebrew 配方的外部 SDK 需提供本机路径。

## HTTP 服务列表

[HTTP 服务](Preview/HTTP.png)和[数据库](Preview/Databases.png)使用相同的端口、状态列和启停按钮。Nginx 行控制整个 HTTP 服务，每个站点各占一行。站点目录或反向代理目标显示在域名下方。启用 HTTPS 后依次显示 HTTP / HTTPS 端口。点击运行中的域名访问站点，点击路径打开目录，右键复制地址或路径。

- 在站点行右侧点击[铅笔按钮](Preview/Site-Editor.png)，可单独修改域名、类型、项目目录、PHP 版本、代理目标、首页、伪静态和 HTTPS。保存会保留该站点的启停选择。配置验证或重载失败时会尝试恢复原配置。
- 点击站点行的垃圾桶图标或右键选择「移除站点」。核对域名并确认后，只移除该行的站点配置。项目目录、隐藏文件、符号链接及其目标全部保留。另一个服务仍使用同一域名时保留该域名的 hosts 映射。
- 点击 Nginx 行的「＋」或「… → 添加站点」即可增加站点。移除最后一个站点后[保留 HTTP 服务](Preview/HTTP-Empty.png)，可以随时重新添加。原服务若仍在运行，未匹配的 HTTP 请求返回 404。
- 运行期间普通修改通过 Nginx 重载生效。首次启用 HTTPS 如需助手提供受限端口，将短暂重启对应的 HTTP 服务。停止状态下修改仅保存配置。
- Nginx 运行时，站点行的「启动」「停止」只切换当前站点。运行中的其他站点不受影响。
- Nginx 停止时，站点显示「已停止」。显示「随服务启动」的站点下次会一同启动。右键即可调整「随 Nginx 启动」。要立即访问某个站点，点击该行「启动」会启动 Nginx、目标站点以及之前选中的站点。启动失败时保留原选择。
- 每次操作都会保存选择，停止或重启 Nginx、退出再打开应用都不会重置。全部站点关闭后，Nginx 仍保留服务端口。要释放端口，请在服务栏停止 Nginx。

## HTTPS、默认首页与伪静态

在「HTTP 服务」点目标域名右侧的「编辑」。也可在服务停止后，通过[编辑服务与站点](Preview/HTTP-Editor-Dark.png)统一设置。

- **HTTPS** 使用 Homebrew 安装的 mkcert。启动时检查已有证书的域名、有效期、签发链和私钥。可用的证书会复用。若站点行出现「信任证书」，点击后在 macOS 钥匙串中确认。本操作只为当前账户的 SSL 用途信任该站点的单域名证书。证书续签后需要重新确认。使用独立证书库的浏览器需自行确认其信任策略。
- **默认首页** 按顺序填写文件名，用空格分隔。留空时，静态站点依次使用 `index.html index.htm`，PHP 站点依次使用 `index.php index.html index.htm`。目录中只有 PHP 首页时请选择 PHP 类型，静态模式会阻止访问 PHP 脚本。
- **伪静态规则** 每个域名单独保存。每行一条 Nginx 指令，可写 `#` 开头的注释。支持站内 `rewrite … last;`，以及末尾一条 `try_files`，其候选项使用 `$uri` 或 `$uri/`，最后一个参数可用站内 URI 或 `=404`。允许粘贴多行 `location / { … }` 外层。反向代理使用独立的代理配置。
- 未填写 `try_files` 时，PHP 站点会回退到首页列表中第一个 PHP 文件并保留查询参数。静态站点或未列出 PHP 入口时，未命中的路径返回 404。

以下两行可将文章路径交给 PHP，同时保留已有静态文件。

```nginx
rewrite ^/article/([0-9]+)$ /index.php?id=$1 last;
try_files $uri $uri/ /index.php?$query_string;
```

静态单页应用可填写 `try_files $uri $uri/ /index.html;`。规则语法可参阅 [Nginx rewrite](https://nginx.org/en/docs/http/ngx_http_rewrite_module.html) 和 [Nginx index](https://nginx.org/en/docs/http/ngx_http_index_module.html)。

## 服务依赖

打开主窗口、保存服务或点击左下角刷新时，应用只对已添加的服务检查依赖。没有配置时跳过。开启代理后会同时检查所设代理端口是否可连接，端口可用并不保证上游下载成功。

点主窗口底部「查看依赖」，可以查看[缺少、复用和受保护的项目](Preview/Dependencies-Protected-Dark.png)。点「补齐依赖」后会重新核对清单，内容变化时需要重新确认。标准依赖通过 [Homebrew 的 `--only-dependencies`](https://docs.brew.sh/Manpage#install-options-formulacask-) 安装。可安全复用本地 OpenSSL 时，Memcached 只需补装缺少的 libevent。若仍需升级受保护的依赖，应用会阻止此次补齐。配置了 HTTPS 的站点还会检查 mkcert，安装它不会自动信任本地根证书。服务本身仍需单独点击「安装」。

检查不会自动添加或信任 Tap。无法匹配的历史版本、不可用的第三方公式会单独列出，不影响其他服务的检查。依赖安装失败可查看 `~/Library/Application Support/DBBrewServer/Homebrew.log`。代理连接失败时，请先启动代理或修正地址，再点「重新检测」。

## 版本与数据

- 点开「版本」时，应用先列出本机安装项，再按服务调用 `brew search` 和 `brew info`。查询按服务名访问 GitHub 上的 Homebrew 公式历史或 MongoDB 官方 Tap，网络不可用时仍可使用本机版本、上次查询结果和手动输入。搜索框支持版本号与 Homebrew 公式，例如 `mysql@8.4`、`postgresql@17`、`php@8.3`、`nginx@1.26.3`。MySQL 也支持四段版本号。历史版本可能需要源码构建，能否成功取决于本机 Homebrew、系统和公式。历史版本需自行维护。MongoDB 的上游版本来源为官方 mongodb/brew。第三方 Tap 仅使用可信来源。
- **指定 PHP 8 补丁版** 例如 `php@8.5.12`，先查找已安装的相同版本。有 OpenSSL 和 pkgconf 时，通过本机 Brew 的版本化配方安装官方 PHP 源码，生成 CLI 和 FPM，保留原有 PHP 链接。[8.5.12](https://www.php.net/releases/index.php?json&version=8.5.12) 和 [8.6.1](https://www.php.net/releases/index.php?json&version=8.6.1) 的官方 SHA-256 已随配方保存，其余补丁版在安装时向 PHP 官网获取校验值。如果缺少构建工具或校验值，会尝试完全匹配的 Brew 配方。无法确认时停止，不会切换到其它补丁版或克隆 `homebrew/core`。
- **PHP 源码备用地址** 与 Homebrew 预编译包分开。8.5.12 可使用上海交大、清华、腾讯云、南大和 PHP 官网，优先匹配所选镜像。8.6.1 优先从 PHP 官网下载，备用地址使用指定提交的 PHP 发行包。Oniguruma 使用独立的备用源。Homebrew 对每个文件校验 SHA-256。
- **其他历史版本** 优先使用已安装的同版本，或匹配 Homebrew 当前提供的同版本配方。如果仍然需要历史配方，应用会先检查本机的 `dbbrew/versions`，再按文件路径查询 [Homebrew 官方仓库](https://github.com/Homebrew/homebrew-core) 的提交记录。匹配到准确版本后，只读取该提交中的一个配方文件，核对配方名称、源码版本和校验值格式，去除原版预编译包信息，再通过 `--skip-link` 安装。
- **下载范围** 一次安装最多查询 3 页提交记录，每页最多 100 条、4 MiB。单个配方文件上限为 256 KiB。已缓存且通过检查的配方可以复用。查不到准确版本、GitHub 限流、网络异常或文件校验失败时，安装会停止。应用不会自动克隆 `homebrew/core`、补齐浅克隆或改装其他版本，也不会清理用户已有的仓库。Homebrew 仍需按安装计划下载源码、依赖或预编译包，这些文件不计入配方大小。
- 不同版本或同版多开使用独立端口。Nginx 配置面向 1.19.5 及以上，默认 HTTP 80、HTTPS 443。程序独立启动 Homebrew 提供的可执行文件，不接管已经运行的 brew services。
- 数据库请选择空的专用目录或本应用已经初始化的兼容目录。引擎数据在所选目录的 `store/`，保留整个目录及隐藏标识。切换目录不会自动搬迁，移除配置不会删除数据或卸载 Brew 软件包。已有外部数据库请通过导出和导入迁移。
- [Memcached](Preview/Memcached.png) 在「数据库」中按需安装。默认监听 `127.0.0.1:11211`，关闭 UDP，缓存容量默认 64 MB。可以分配不同的端口和容量同时运行多个版本。缓存仅保存在内存中，停止后清空。
- 新建数据库仅绑定 127.0.0.1，初始免密，仅适合可信的单用户开发机。MySQL 和 MariaDB 使用 root，PostgreSQL 使用 postgres，Redis 和 MongoDB 默认无认证。
- 配置、运行目录与日志位于 `~/Library/Application Support/DBBrewServer`。主窗口状态反映本应用启动的进程。站点和服务预览图使用示例数据。

## 本地构建

安装 Xcode 15 或更新版本。SwiftPM 在当前架构构建，无需联网下载 Swift 包。

```sh
swift test
swift run DBBrewServer --render-ui
Scripts/package.sh
```

第二行仅在 Debug 下导出界面预览。打包脚本输出本机架构的 `dist/DB Brew Server.app` 和 `dist/DB-Brew-Server.zip`，使用本地临时签名。若任一产物达到 10,000,000 字节，构建失败。服务与依赖不计入应用包。


## 本机功能验收

`swift run DBBrewServer --smoke` 使用已安装的服务、随机回环端口和临时数据目录执行读写或站点验证。也可指定参数，如 `--smoke nginx php@8.5.12 php@8.6.0 php@8.6.1`。`--test-store 8.5.12` 在临时工作区验证网站、多版本并行、进程共享、启动失败回滚、旧配置和退出回收，需要另一个已安装的 PHP 版本。`--check-mirrors` 直连检测内置源。该命令不会安装软件。HTTPS 用临时 CA 验签，不写入系统信任。测试日志保存在 `.build/acceptance/`。

调试版另提供 `--test-install`。它会实际安装参数指定的软件，走与界面相同的预检流程，已安装的兼容版本会直接复用。发行版不包含验收命令。

PECL 联网验证默认关闭。`DBBREW_PECL_LIVE=1 swift test` 会在临时目录下载并编译 APCu 和 Xdebug。另设 `DBBREW_PECL_DEPS=1` 可验证 Redis、igbinary、现有 zstd 和 YAML 依赖计划。若设置 `DBBREW_TEST_LIBYAML` 为临时 libyaml 前缀，还会实际构建 YAML 扩展。设置 `DBBREW_TEST_LIBMEMCACHED` 为临时 libmemcached 前缀，可验证 memcached 3.4.0 在 CLI 与 PHP-FPM 中的加载以及站点的 SASL 支持。设置 `DBBREW_TEST_SWOOLE_LIVE=1` 或将 `DBBREW_TEST_IMAGEMAGICK` 设为临时 ImageMagick 前缀，可分别验证 Swoole 默认安装和 Imagick 图片读写。单独设置 `DBBREW_TEST_BUNDLED=1` 可在双版本临时站点测试 IPC 模块补装与停用。联网测试会执行上游的第三方代码，需要本机安装 PHP 8.5.12、Nginx 和相应编译工具。缺库时不会替用户升级或安装系统软件。
