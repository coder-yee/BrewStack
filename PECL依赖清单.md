# PECL 扩展依赖清单

适用于 DB Brew Server 的 macOS 版本，清单核对日期为 2026 年 12 月 19 日。2026 年 12 月 23 日更新了 Swoole 和 Imagick 的依赖与编译兼容说明。

在「PHP 管理器」找到站点使用的 PHP，点击「管理扩展」→「在线安装」，选扩展和版本。**以所选发行版、编译选项和安装计划为准**。同一扩展的不同版本可能改变默认选项、所需库及 PHP 版本范围。

例如安装 Redis 时，在「编译选项」填写 `--enable-redis-igbinary --enable-redis-zstd`。若本机均未安装，计划中会分别列出 **PECL** 的 `igbinary` 和 **Homebrew** 的 `zstd`。已满足的依赖会显示在「复用」中。点击「确认安装」前可以修改选项并查看更新后的计划。

## 如何看安装计划

| 项目 | 应用如何处理 |
| --- | --- |
| 已安装的 PHP 模块 | 读取所选版本的 `php.ini` 和实际加载的模块。符合版本约束的直接复用，受管理且已停用的模块可列入重新启用计划。 |
| 前置 PECL 扩展 | 根据发行包声明的依赖和已识别的选项，先处理前置扩展。版本要求冲突、存在循环或找不到可用版本时停止。 |
| PHP 编译时提供的模块 | `mbstring`、`sockets`、`PDO` 等必须在所选 PHP 中可用。缺少这类模块时，需选择带有相应功能的 PHP 构建。单独安装同名原生库不能替代 PHP 模块。 |
| Homebrew 原生库 | 检查已识别库的头文件、动态库或工具，优先复用。缺少的库及 Brew 解析出的依赖先列入计划，确认后再安装。若需要升级已有包或发生链接冲突，应用会停止。 |
| macOS SDK | 指定的绝对安装路径优先，其次复用已安装的库。下表标明支持 SDK 的项目还会检查当前 SDK 内的头文件与对应链接文件。检查不通过时，仍按 Homebrew 安装计划处理，保留升级和链接保护。 |
| 其他条件 | 上游脚本还会检查操作系统、CPU 架构、编译器、SDK、库版本和可选功能。未列入计划的第三方驱动、专有 SDK 或特殊编译环境需要另行准备。 |

编译时使用当前 PHP 安装目录的 [`phpize`](https://www.php.net/manual/en/install.pecl.phpize.php) 和 [`php-config`](https://www.php.net/manual/en/install.pecl.php-config.php)。应用检查 [autoconf](https://formulae.brew.sh/formula/autoconf) 和 [pkgconf](https://formulae.brew.sh/formula/pkgconf)（提供 `pkg-config`）。本机还需有可用的 Xcode 命令行工具、macOS SDK 和 `make`。下文的「无」仅指默认构建通常不需额外安装该扩展专用的原生库。

**自动补齐范围**　原生库检查覆盖下表中常见的图像、缓存、压缩、网络及数据库扩展，并按已识别的编译开关增减依赖。MongoDB 独立加密库、Microsoft ODBC 驱动和下文列出的外部 SDK，若未出现在安装计划中，需另行核对。应用不会依据任意源码包里的字符串直接执行 Brew 安装。

## 缓存与序列化

| 扩展与参考发行版 | 必需库或默认配置 | 选配条件与 PHP 前置项 |
| --- | --- | --- |
| [memcache 8.2](https://pecl.php.net/package/memcache/8.2) | [zlib](https://formulae.brew.sh/formula/zlib) 可复用 macOS SDK，默认使用 PHP `session`。若 PHP 只提供 Zend 新头文件，构建 8.2 时在临时目录补齐兼容入口。 | `--disable-memcache-session` 可关闭会话支持。见[编译检查](https://github.com/php/pecl-caching-memcache/blob/master/config9.m4)。 |
| [memcached 3.4.0](https://pecl.php.net/package/memcached/3.4.0) | [libmemcached](https://formulae.brew.sh/formula/libmemcached) 和 zlib。默认开启 `session` 和 SASL，客户端库需支持 SASL。优先使用已安装的库。缺少 zlib 或 [cyrus-sasl](https://formulae.brew.sh/formula/cyrus-sasl) 时，分别检查 macOS SDK 的头文件和链接文件，齐全的库直接复用。 | `--disable-memcached-sasl` 可关认证功能。协议支持另需 libevent，Zstd 支持需 zstd。选择序列化器时需要相应的 PHP `igbinary` 或 `msgpack` 2.0 以上及头文件。见 [PHP 手册](https://www.php.net/manual/en/memcached.requirements.php)和[编译检查](https://github.com/php-memcached-dev/php-memcached/blob/master/config.m4)。 |
| [redis 6.3.0](https://pecl.php.net/package/redis/6.3.0) | 无。使用 PHP `hash`，默认开启 `session` 和 `json` 支持 | `--enable-redis-igbinary`、`--enable-redis-msgpack` 分别需要对应 PHP 模块及头文件，其中 msgpack 至少 2.0.3。开启 Zstd、LZ4 时分别需 [zstd](https://formulae.brew.sh/formula/zstd)、[lz4](https://formulae.brew.sh/formula/lz4)。LZF 可用包内实现，指定系统实现时需 [liblzf](https://formulae.brew.sh/formula/liblzf)。见[上游选项](https://github.com/phpredis/phpredis/blob/6.3.0/config.m4)。 |
| [APCu](https://pecl.php.net/package/apcu)、[igbinary](https://pecl.php.net/package/igbinary)、[msgpack](https://pecl.php.net/package/msgpack) | 默认无 | 其他扩展需要集成 APCu 或使用 igbinary、msgpack 序列化时，还应核对所选 PHP 的扩展头文件和加载顺序。 |

安装上述 PHP 客户端扩展时，无需同时安装 Redis 或 Memcached 服务端。若只需 Redis 的 LZ4 压缩，选择 Redis 的编译选项即可。核对时 [PECL 官方包目录](https://pecl.php.net/rest/p/packages.xml)没有独立的 `lz4` 条目。

## 图像、压缩与数据格式

| 扩展 | 必需库或默认配置 | 选配条件与注意事项 |
| --- | --- | --- |
| [imagick](https://pecl.php.net/package/imagick) | [imagemagick](https://formulae.brew.sh/formula/imagemagick)，需 MagickWand、MagickCore 及相应开发文件 | `--with-imagick=/安装前缀` 可指定完整版本。常规安装需要升级已有库时，可用现成的 pkgconf 和固定校验值的独立配方 `dbbrew-imagemagick@7.1.2.38`，内含 JPEG、PNG、WebP、GIF 和 FreeType 支持，不含 HEIC、TIFF。见[上游检查](https://github.com/Imagick/imagick/blob/master/imagemagick.m4)。 |
| [gmagick](https://pecl.php.net/package/gmagick) | [graphicsmagick](https://formulae.brew.sh/formula/graphicsmagick) | 2.0.5RC1 起上游要求 GraphicsMagick 1.3.20 以上。不能用 ImageMagick 的头文件替代。 |
| [vips](https://pecl.php.net/package/vips) | [vips](https://formulae.brew.sh/formula/vips) | 通过 `pkg-config` 查找 libvips，见[编译检查](https://github.com/libvips/php-vips-ext/blob/master/config.m4)。 |
| [yaml](https://www.php.net/manual/en/yaml.requirements.php) | [libyaml](https://formulae.brew.sh/formula/libyaml) | 需要 C 库的 `yaml.h`。 |
| [zip](https://www.php.net/manual/en/zip.requirements.php) | [libzip](https://formulae.brew.sh/formula/libzip) | 先检查 PHP 是否已加载 `zip`。加密、进度和取消回调对 libzip 版本有不同要求。 |
| [zstd](https://github.com/kjdev/php-ext-zstd/blob/master/config.m4)、[brotli](https://github.com/kjdev/php-ext-brotli/blob/master/config.m4) | 发行包默认包含压缩库源码 | 选择 `--with-libzstd` 或 `--with-libbrotli` 时需外部 zstd 或 [brotli](https://formulae.brew.sh/formula/brotli)。显式开启 APCu 集成时还需 APCu 头文件。 |
| [uuid 1.3.0](https://github.com/php/pecl-networking-uuid/blob/master/config.m4) | [util-linux](https://formulae.brew.sh/formula/util-linux) 提供 libuuid | 上游检查 `uuid/uuid.h` 并链接 `-luuid`。macOS SDK 有同名头文件仍可能缺库。使用 `--with-uuid` 指向库前缀即可，无需全局链接。 |
| [protobuf](https://pecl.php.net/package/protobuf) | 发行包默认包含所需实现 | 生成消息类所用的 `protoc` 是另一项开发工具。安装 PHP 运行模块无需自动安装整个代码生成工具链。 |

## 网络、数据库与异步框架

| 扩展 | 必需库或默认配置 | 选配条件与 PHP 前置项 |
| --- | --- | --- |
| [ssh2 1.6.1](https://pecl.php.net/package/ssh2/1.6.1) | [libssh2](https://formulae.brew.sh/formula/libssh2) 1.9.0 以上及匹配的加密后端 | 头文件与实际链接库需一致。参见 [PHP 手册](https://www.php.net/manual/en/ssh2.requirements.php)。 |
| [rdkafka](https://github.com/arnaud-lb/php-rdkafka/blob/master/config.m4) | [librdkafka](https://formulae.brew.sh/formula/librdkafka) | 最低版本随扩展版本变化。SASL、TLS 能力取决于客户端库的构建。 |
| [amqp](https://github.com/php-amqp/php-amqp/blob/latest/config.m4) | [rabbitmq-c](https://formulae.brew.sh/formula/rabbitmq-c) 提供 librabbitmq | 2.3.0 要求 librabbitmq 0.8.0 以上，路径选项为 `--with-librabbitmq-dir`。 |
| [event 4.0.2](https://pecl.php.net/package/event/4.0.2) | [libevent](https://formulae.brew.sh/formula/libevent)，默认启用额外协议、OpenSSL 和 PHP `sockets` | 启用 TLS 时，libevent 与 PHP 使用的 OpenSSL 版本需匹配。可按需选 `--without-event-openssl` 或 `--disable-event-sockets`。见[依赖说明](https://www.php.net/manual/en/event.requirements.php)。 |
| [zmq](https://www.php.net/manual/en/zmq.requirements.php) | [zeromq](https://formulae.brew.sh/formula/zeromq) 提供 libzmq | CZMQ 属于可选功能，老发行版可能只兼容 CZMQ 2.x。 |
| [swoole 6.3.2](https://pecl.php.net/package/swoole/6.3.2) | Swoole 5 和 6 优先复用已有 Brotli 编解码库，缺少时自动传入 `--disable-brotli`。显式 `--enable-brotli` 时仍检查并按需补齐依赖 | 按功能可能需要 OpenSSL、curl、c-ares、zstd、libpq、SQLite、unixODBC 或 libssh2。curl 和 SQLite 可复用 macOS SDK，仍需通过上游的 `pkg-config` 版本检查。启用套接字、MySQL、PDO 驱动时核对 PHP `sockets`、`mysqlnd`、`PDO`。见[构建选项](https://github.com/swoole/swoole-src/blob/master/config.m4)。 |
| [openswoole 26.11.1](https://pecl.php.net/package/openswoole/26.11.1) | 默认未启用 OpenSSL、HTTP/2、MySQL、sockets、curl Hook 和 PostgreSQL | 按功能核对 OpenSSL、curl、c-ares、libpq 和 PHP 对应模块。`--enable-hook-curl` 可以复用 macOS SDK 的 curl。该版本带有 nghttp2 HPACK 代码。见[构建选项](https://github.com/openswoole/ext-openswoole/blob/master/config.m4)。 |
| [mongodb](https://www.php.net/manual/en/mongodb.installation.manual.php) | 默认内含 libbson、libmongoc、libmongocrypt。PHP 需 `date`、`hash`、`json`、`SPL` 等模块 | `--with-mongodb-system-libs` 切换到外部 [mongo-c-driver](https://formulae.brew.sh/formula/mongo-c-driver)。客户端加密还可能需要匹配的 libmongocrypt。使用内置驱动时检测 Snappy、Zstd、zlib、SASL 和 TLS。显式选择系统 zlib 或 Cyrus SASL 时可复用 macOS SDK。选择外部驱动时不重复申请内置驱动的依赖。 |
| [grpc](https://pecl.php.net/package/grpc) | PECL 发行版包含 gRPC 核心源码，需要支持相应 C++ 标准的编译器 | 大型编译需预留时间和磁盘空间。应用层的 Composer 包、消息类及可选 protobuf 模块独立处理。见[构建脚本](https://github.com/grpc/grpc/blob/master/config.m4)及 [PHP 快速入门](https://grpc.io/docs/languages/php/quickstart/)。 |
| [sqlsrv、pdo_sqlsrv](https://learn.microsoft.com/en-us/sql/connect/php/installation-tutorial-linux-mac) | [unixodbc](https://formulae.brew.sh/formula/unixodbc) 头文件和库，`pdo_sqlsrv` 另需 PHP `PDO` | 两个扩展可独立安装。真正连接 SQL Server 还需 Microsoft ODBC Driver for SQL Server，需另行安装并接受厂商许可。 |
| [cassandra 1.3.2](https://pecl.php.net/package/cassandra/1.3.2) | [cassandra-cpp-driver](https://formulae.brew.sh/formula/cassandra-cpp-driver)、[libuv](https://formulae.brew.sh/formula/libuv)、[gmp](https://formulae.brew.sh/formula/gmp)，PHP 需 `SPL` | 该发行版发布于 2017 年。先确认所选 PHP 与 C++ 驱动 API 兼容，备齐库仍可能无法在 PHP 8 上编译。 |

## 其他常见前置项

| 扩展 | 检查重点 |
| --- | --- |
| [Xdebug 3.5.3](https://github.com/xdebug/xdebug/blob/3.5.3/config.m4) | 要求 PHP ≥ 8.0 且 < 8.6。压缩性能分析文件可用 zlib。以 `zend_extension` 加载，避免再写一条普通 `extension`。 |
| [libsodium](https://www.php.net/manual/en/sodium.installation.php) | PECL 包名为 `libsodium`，PHP 模块名为 `sodium`。PHP 从 7.2 起随源码提供，先检查是否已启用。确需单独编译时需 [libsodium](https://formulae.brew.sh/formula/libsodium)。 |
| [mailparse](https://www.php.net/manual/en/mailparse.installation.php) | PHP `mbstring` 必须先加载。 |
| [pecl_http](https://github.com/m6w6/ext-http/blob/master/config9.m4) | 需 [raphf](https://github.com/m6w6/ext-raphf) 及头文件。zlib 和 curl 可复用 macOS SDK，curl 还需可用的 `curl-config`。已加载的 raphf 和配套头文件会用于隔离构建。显式指定 `--with-http-libcurl-dir`、`--with-http-libevent-dir` 等选项时，按需检查 curl、libevent、Brotli、ICU、libidn 或 libidn2。 |
| [uv](https://pecl.php.net/package/uv)、[gnupg](https://www.php.net/manual/en/gnupg.requirements.php)、[rrd](https://pecl.php.net/package/rrd) | 分别检查 [libuv](https://formulae.brew.sh/formula/libuv)、[gpgme](https://formulae.brew.sh/formula/gpgme)、[rrdtool](https://formulae.brew.sh/formula/rrdtool)。 |
| [oauth](https://www.php.net/manual/en/oauth.requirements.php) | PHP 需 `hash`、`pcre`。显式 `--with-curl` 时检查支持 HTTPS 的 libcurl。编译 2.0.10 时，应用在临时副本中为上游脚本补充已选 Homebrew 库或 macOS SDK 的搜索目录。若无需该功能，可用 `--without-curl`。 |
| [intl](https://www.php.net/manual/en/intl.requirements.php)、[idn](https://pecl.php.net/package/idn) | 分别依赖 [ICU](https://formulae.brew.sh/formula/icu4c@79) 和 [libidn](https://formulae.brew.sh/formula/libidn)。先检查 PHP 是否已提供 `intl`。 |
| [xmldiff](https://pecl.php.net/package/xmldiff)、[tidy](https://pecl.php.net/package/tidy) | xmldiff 需要 PHP `dom` 和 `libxml`，以及提供 `xml2-config` 的 [libxml2](https://formulae.brew.sh/formula/libxml2)。tidy 使用 [tidy-html5](https://formulae.brew.sh/formula/tidy-html5)。两者都可检查 macOS SDK。XMLDiff 1.1.6 在临时目录使用 C++11 和 libc++。旧版扩展仍需兼容所选的 PHP。 |
| [leveldb](https://pecl.php.net/package/leveldb)、[libevent](https://pecl.php.net/package/libevent)、[yac](https://pecl.php.net/package/yac) | 前两项分别检查 [leveldb](https://formulae.brew.sh/formula/leveldb)、libevent。yac 默认使用内置压缩实现，显式 `--with-system-lz4` 时检查 lz4。 |
| Gearman、[MaxMindDB](https://github.com/maxmind/MaxMind-DB-Reader-php/blob/main/ext/config.m4) | 分别检查 [gearman](https://formulae.brew.sh/formula/gearman) 和 [libmaxminddb](https://formulae.brew.sh/formula/libmaxminddb)。如选用包含内置源码的 MaxMindDB 并启用 `--with-maxminddb-bundled`，跳过外部库。 |

### 需要本地 SDK 的扩展

核对时 Homebrew 核心目录未列出 UW c-client 和 libmcrypt。应用会先检查本机安装目录及指定路径中的开发头文件，缺少时提示具体参数，不自动添加第三方 Tap。下列参数中的目录需替换为本机安装前缀。

| 扩展 | 编译选项与目录 |
| --- | --- |
| [imap](https://www.php.net/manual/en/imap.requirements.php) | `--with-imap=/path/to/c-client`。例如应能找到 `include/c-client/rfc822.h` 和匹配的 `lib/libc-client.a`。1.0.3 默认启用 [Kerberos](https://formulae.brew.sh/formula/krb5) 和 OpenSSL，按 c-client 的编译配置决定是否使用 `--without-kerberos` 或 `--without-imap-ssl`。 |
| [mcrypt](https://www.php.net/manual/en/mcrypt.requirements.php) | `--with-mcrypt=/path/to/libmcrypt`。需要 `include/mcrypt.h` 与匹配的 libmcrypt 2.5.6 或更高版本。 |

## 核对与排错

1. 在该 PHP 版本的命令行里用 `php --ini` 核对加载路径，用 `php -m` 查看模块，用 `php --ri redis` 等命令查看扩展详情。
2. 缺少 `.h`、`.pc` 或链接库时，核对安装计划与编译日志。已能用命令行加载某个 PHP 扩展，并不代表其供其他扩展编译的头文件也已安装。
3. 对照所选发行版的 `package.xml` 和源码中的 `config.m4`、`config9.m4`。例如 [Redis 6.3.0 的发行清单](https://pecl.php.net/rest/r/redis/package.6.3.0.xml)和[对应源码](https://github.com/phpredis/phpredis/blob/6.3.0/config.m4)分别提供默认选项与编译检查。上游开发分支仅供对照。

本清单供核对依赖，不限制在线扩展目录。应用自动检查的精确范围见[原生库映射](Sources/BrewCore/PECLLibraries.swift)、[其他库与 SDK 检查](Sources/BrewCore/PECLExtraLibraries.swift)、[PHP 前置项解析](Sources/BrewCore/PECLDependencyGraph.swift)和[安装计划](Sources/BrewCore/PECLPlan.swift)。实际安装结果请查阅[本机测试报告](测试报告.md)。
