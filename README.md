# Aurora MySQL → EC2 MySQL 8.4 일일 백업/복구 (MySQL Shell)

Aurora MySQL 3.x(8.0) 클러스터 2대의 **reader 인스턴스**에서 스키마 4개(2+2)를 `util.dumpSchemas`로 EC2 로컬 EBS에 덤프하고,
같은 EC2의 MySQL 8.4에 `util.loadDump`로 **매일 덮어써서** 복구한다. 덤프는 최신 성공본 1개만 보관한다.

```
Aurora A reader ─┐  dumpSchemas (consistent:false, zstd, 병렬)
                 ├──────────────▶ /backup/mysqlsh/YYYYMMDD_HHMMSS/{aurora_a,aurora_b}
Aurora B reader ─┘                                   │
                                                     ▼  loadDump (DROP 후 적재, redo off)
                                              EC2 MySQL 8.4 (localhost)
```

## 구성

| 파일 | 역할 |
|------|------|
| `conf/backup.env` | 모든 설정 (비밀번호 제외) |
| `bin/run_backup.sh` | 전체 실행: precheck → dump → load → verify → cleanup (cron 대상) |
| `bin/10_precheck.sh` | mysqlsh 버전, 접속, **reader 여부**, 스키마 존재, 덤프/데이터 디스크 용량 |
| `bin/20_dump.sh` | 소스별 `util.dumpSchemas` (2대 병렬) |
| `bin/30_load.sh` | 대상 튜닝(local_infile, redo off) → 스키마 DROP → `util.loadDump` → 튜닝 원복(trap) |
| `bin/40_verify.sh` | 소스↔대상 객체 목록(테이블/뷰/루틴/트리거/이벤트) 비교, 선택적 행 수 비교 |
| `bin/50_cleanup.sh` | 덤프 보관(KEEP_DUMPS), 로그 보관(LOG_KEEP_DAYS) |
| `bin/check_upgrade.sh` | (1회성) 소스의 8.4 업그레이드 호환성 점검 |
| `bin/status.sh` | 실행 중인 백업의 단계, 경과 시간, 소스별 덤프/로드 진행률 보기 |
| `bin/iosum.sh` | 장치별 IOPS·MB/s(장치별 한도 대비 %), 대기·큐, 디스크 사용량, CPU/iowait/idle, I/O 상위 프로세스 요약 |
| `lib/*.js` | mysqlsh에서 실행하는 JS. 입력은 환경변수(JSON)로 전달 |

## 1. 사전 준비 (1회)

### 1-1. EC2
- MySQL Shell **8.4 LTS 이상** 설치 (대상 서버 버전 이상이어야 함)
- 필요한 명령: `bash 4+`, `flock`, `numfmt`, `find`(GNU), `curl` — Amazon Linux 기본 포함
- 덤프용 EBS를 데이터 볼륨과 분리해서 `/backup`에 마운트 (gp3, throughput 상향 권장)
  - 크기: 덤프 1벌(zstd, 원본 data의 약 20~50%) × **2** (새 덤프가 성공해야 이전 덤프를 지우므로)
  - 용량이 부족하면 `DELETE_OLD_BEFORE_DUMP=true` (새 덤프 전에 이전 덤프 삭제; 덤프가 실패하면 보관본이 0개가 됨)
- 저장소의 파일을 서버로 복사한 뒤 `chmod +x bin/*.sh`

### 1-2. Aurora 소스 계정 (클러스터 2개 각각, writer에서 실행)
```sql
CREATE USER 'backup_user'@'<EC2 사설 IP 또는 대역>' IDENTIFIED BY '********';
GRANT SELECT, SHOW VIEW, EVENT, TRIGGER, PROCESS, REPLICATION CLIENT ON *.* TO 'backup_user'@'<...>';
```

### 1-3. 대상 EC2 MySQL 계정
```sql
CREATE USER 'restore_admin'@'127.0.0.1' IDENTIFIED BY '********';
GRANT ALL PRIVILEGES ON *.* TO 'restore_admin'@'127.0.0.1';
-- ALL ON *.* 에 INNODB_REDO_LOG_ENABLE, SYSTEM_VARIABLES_ADMIN 등 동적 권한 포함
```
대상의 `sql_require_primary_key`는 OFF여야 한다 (PK 없는 테이블 로드 실패 방지; precheck와 load가 DROP 전에 확인).

### 1-4. 비밀번호 저장 (credential store, 실행 계정으로 1회)
스크립트에는 비밀번호를 넣지 않는다. cron을 돌릴 OS 계정으로 아래를 실행해 `~/.mylogin.cnf`에 저장한다.
```bash
mysqlsh --credential-store-helper=login-path --save-passwords=always \
        --uri backup_user@aurora-a-reader-1.xxxx.rds.amazonaws.com:3306 --sql -e "SELECT 1"
mysqlsh --credential-store-helper=login-path --save-passwords=always \
        --uri backup_user@aurora-b-reader-1.xxxx.rds.amazonaws.com:3306 --sql -e "SELECT 1"
mysqlsh --credential-store-helper=login-path --save-passwords=always \
        --uri restore_admin@127.0.0.1:3306 --sql -e "SELECT 1"
# 확인
mysqlsh --credential-store-helper=login-path --js -e "println(shell.listCredentials())"
```
스크립트는 stdin을 `/dev/null`로 실행한다. 그래서 비밀번호가 저장되어 있지 않으면 프롬프트에서 멈추지 않고 바로 실패한다.

### 1-5. 설정
`conf/backup.env`에서 `SOURCE_*_URI`, `SOURCE_*_SCHEMAS`, `TARGET_URI`, `BACKUP_ROOT`, 스레드 수를 수정한다.
- 소스 URI에는 **reader 인스턴스 엔드포인트**를 쓴다. 클러스터 reader 엔드포인트(`cluster-ro-`)는 커넥션마다 다른 reader로 분산되므로 쓰지 않는다.
- writer를 잘못 지정하면 `innodb_read_only=0`으로 감지되어 precheck에서 실패한다.

## 2. 첫 실행 순서

```bash
bin/check_upgrade.sh                 # 1) 8.0 → 8.4 호환성 점검 (1회)
bin/10_precheck.sh                   # 2) 환경 점검
bin/run_backup.sh --dry-run          # 3) 덤프 대상/옵션 확인 (파일 생성 없음)
nohup bin/run_backup.sh &            # 4) 리허설: 실제 소요 시간, 덤프 크기 측정
```
리허설 결과를 보고 `DUMP_THREADS`, `LOAD_THREADS`, `DUMP_SIZE_RATIO`를 조정한다.

## 3. cron 등록

```cron
# 매일 01:00 (서버 시간대 확인)
0 1 * * * /opt/mysqlsh-backup/bin/run_backup.sh >/dev/null 2>&1
```
- 로그: `$LOG_DIR/backup_YYYYMMDD_HHMMSS.log`
- 중복 실행은 `flock`으로 막는다. 이전 실행이 아직 돌고 있으면 새 실행은 즉시 실패하고 알림을 보낸다.
- `SLACK_WEBHOOK_URL`을 설정하면 성공/실패 알림을 보낸다.

## 4. 운영

### 특정 단계만 다시 실행
```bash
# 덤프는 성공했고 로드/검증만 다시
bin/run_backup.sh --steps load,verify,cleanup --run-dir /backup/mysqlsh/20261204_010000
# 검증만
bin/run_backup.sh --steps verify --run-dir /backup/mysqlsh/20261204_010000
```
- 로드는 항상 DROP 후 처음부터 적재한다. 같은 덤프로 몇 번을 다시 실행해도 결과가 같다.
- 덤프 단계를 같은 RUN_DIR로 다시 실행하면 불완전한 덤프 디렉터리를 지우고 처음부터 다시 받는다.

### 성공 판정
`load`와 `verify`가 모두 통과한 실행 디렉터리에만 `.success`가 생긴다. cleanup은 `.success`가 있는 최신 `KEEP_DUMPS`개만 남기고 나머지(실패한 것 포함)를 지운다.
`KEEP_DUMPS=0`이면 이번 실행이 성공했을 때 이번 덤프까지 지운다. 덤프 파일은 남지 않고 대상 EC2의 데이터만 남는다. 실패한 실행의 덤프는 다시 로드할 수 있도록 남겨 둔다.

### 진행률 보기
```bash
bin/status.sh                    # 한 번 보기
watch -n 5 bin/status.sh         # 5초마다 갱신
```
```
실행 ID : 20261208_010000    단계: precheck,dump,load,verify,cleanup
시작    : 2026-12-08 01:00:00    경과: 01h23m10s
실행 중 : 예
상태    : 실행 중: load

[dump aurora_a]              완료 (00h41m20s)  (42분 전 갱신)
[dump aurora_b]              완료 (00h38m02s)  (45분 전 갱신)
[load aurora_a (schema_a1)]  8 thds loading | 45% (200.1 GB / 445.0 GB), 95.2 MB/s ..., 120 / 300 tables done  (0초 전 갱신)
[load aurora_b]              대기  (42분 전 갱신)
```
- mysqlsh의 진행률 출력(`showProgress`)은 `\r`로 같은 줄을 계속 덮어쓴다. 그대로 로그에 쌓으면 커지므로, 진행률만 떼어 `$LOG_DIR/progress/`의 소스별 파일에 **최신 1줄만** 덮어쓴다.
- backup 로그에는 `PROGRESS_LOG_INTERVAL`초(기본 600)마다 `[progress]` 한 줄씩만 남긴다. 나중에 속도 추이를 볼 수 있다.
- GNU awk(gawk)가 필요하다(Amazon Linux 기본). 없으면 진행률 표시만 자동으로 꺼지고 백업은 그대로 동작한다. `SHOW_PROGRESS=false`로 끌 수도 있다.
- 로드 진행률이 100%로 보인 뒤에도 한동안 계속되는 것은 정상이다. 데이터를 서버로 다 보낸 뒤에도 서버의 적재, 인덱스 생성, ANALYZE가 이어진다.

### 디스크 I/O 요약 보기
`iostat -x`와 `pidstat -d`(sysstat)를 같은 구간에 측정해 필요한 값만 보여 준다.
```bash
bin/iosum.sh                     # 5초 간격, Ctrl-C까지 반복
bin/iosum.sh 10 3                # 10초 간격 3회
IOPS_LIMIT="nvme1n1=6000,nvme0n1=3000" bin/iosum.sh       # 장치마다 다른 한도
IOPS_LIMIT=6000 MBPS_LIMIT="125,nvme1n1=250" DEVICES="nvme1n1 nvme0n1" bin/iosum.sh
```
```
=== 2026-12-11 10:00:05  (5초 평균) ===
CPU  used  18.7% (user 16.2 / sys 2.5)   iowait  74.9%   idle   6.5%   steal 0.0%
DEVICE    MOUNT            LIMIT IO/MB  IOPS (read/write)  IOPS%     MB/s (read/write)    MB%  await ms r/w  queue  DISK used/size
nvme0n1   /,/boot            3000/125    494 ( 460/  33)    16%    23.8 ( 23.5/  0.3)    19%    0.7/0.9       0.4  38G/100G (38%)
nvme1n1   /data              6000/125   3003 (1499/1504)    50%    46.9 ( 23.4/ 23.5)    38%   18.7/20.2     58.4  620G/1000G (62%)
I/O 상위 프로세스 (MB/s)
  PID          read    write  command
  2345         23.4     23.5  mysqld
```
(숫자는 출력 형식을 보여 주기 위한 예시)

- `LIMIT IO/MB`: 그 장치에 적용한 한도(IOPS / MB/s). `IOPS%`, `MB%`는 이 한도 대비 사용률이다.
- 한도 지정 형식(`IOPS_LIMIT`, `MBPS_LIMIT`): 쉼표로 구분한 `장치=값` 목록. `=` 없는 값은 나머지 장치의 기본값이다.
  예) `6000`, `nvme1n1=6000,nvme0n1=3000`, `3000,nvme1n1=6000`. 지정하지 않은 장치는 gp3 기본값(3000 IOPS / 125 MB/s).
- `DISK used/size`: 그 장치에 마운트된 파일시스템들의 사용량 합계(`df`). 마운트되지 않은 장치는 `-`.
  InnoDB 정렬 임시 파일처럼 삭제된 채 열려 있는 파일도 `df`에는 포함된다(`du`에는 안 보임).
- `await ms r/w`: 요청 1건이 끝날 때까지 걸린 평균 시간(대기 포함). `queue`: 장치에 쌓여 있는 평균 요청 수(`aqu-sz`). 한도에 걸리면 IOPS는 더 늘지 않고 이 두 값이 커진다.
- 장치는 지정하지 않으면 마운트된 디스크를 모두 보여 준다.
- `pidstat`이 없으면 프로세스 목록만 생략한다. root로 실행해야 다른 계정의 프로세스(mysqld)도 보인다.

### 로그
| 파일 | 내용 | 정리 |
|------|------|------|
| `$LOG_DIR/backup_<RUN_ID>.log` | 실행 전체 로그 (단계별 결과, 로드 경고 건수와 예시 몇 줄) | `LOG_KEEP_DAYS`일 후 자동 삭제 |
| `$LOG_DIR/mysqlsh_<RUN_ID>.log` | mysqlsh 자체 로그 (`MYSQLSH_LOG_LEVEL` 기준) | `LOG_KEEP_DAYS`일 후 자동 삭제 |
| `~/.mysqlsh/mysqlsh.log` | mysqlsh를 직접 실행하거나 단계 스크립트를 단독으로 실행할 때 쓰는 기본 로그 | logrotate (아래) |

- `MYSQLSH_LOG_LEVEL="error"`(기본): 소스의 잘못된 ENUM 값 등으로 매일 반복되는 로드 경고(1265)를 mysqlsh 로그에 남기지 않는다. Docker 테스트에서 경고 약 4천 건 기준으로 `warning`일 때 765KB, `error`일 때 0바이트였다.
- 경고를 자세히 조사해야 할 때만 `warning`으로 바꾼다.

logrotate 설치 (백업을 root가 아닌 계정으로 실행하면 파일 안의 경로를 수정):
```bash
sudo cp conf/logrotate.mysqlsh-backup /etc/logrotate.d/mysqlsh-backup
sudo chmod 644 /etc/logrotate.d/mysqlsh-backup
sudo logrotate -d /etc/logrotate.d/mysqlsh-backup    # 점검 (변경 없음)
sudo logrotate -f /etc/logrotate.d/mysqlsh-backup    # 지금 쌓인 큰 로그를 바로 회전
```
주 1회 또는 100MB를 넘으면 회전하고, 압축해서 4개까지 보관한다.

### redo log 수동 복구
`LOAD_DISABLE_REDO_LOG=true`이면 로드하는 동안 redo log를 끄고, 끝나면(실패해도) trap에서 다시 켠다. 프로세스가 `kill -9` 등으로 강제 종료되었다면 아래로 확인하고 직접 켠다.
```sql
SHOW GLOBAL STATUS LIKE 'Innodb_redo_log_enabled';
ALTER INSTANCE ENABLE INNODB REDO_LOG;
```
> redo log가 꺼진 동안 mysqld가 비정상 종료되면 **인스턴스 전체를 복구할 수 없다**(재초기화 후 다시 로드).
> 이 서버가 백업 전용이고 매일 덮어쓰는 용도이므로 감수할 수 있는 위험으로 보고 기본값을 켜 두었다. 감수할 수 없다면 `false`로 바꾼다.

### 대상 사용 불가 시간
매일 로드하는 동안(DROP부터 로드 완료까지) 대상의 4개 스키마는 비어 있거나 일부만 적재된 상태다.

## 5. 테이블만 백업/복구 (`DUMP_TABLES_ONLY`)

`DUMP_TABLES_ONLY=true`이면 **테이블(구조+데이터)만** 백업하고 복구한다.

| 객체 | 처리 |
|------|------|
| 테이블 | 포함 |
| 이벤트 / 함수·프로시저 / 트리거 | `events` / `routines` / `triggers: false` |
| 뷰 | 덤프 직전에 소스의 뷰 목록을 조회해 `excludeTables`에 넣어 제외 (뷰만 끄는 옵션이 없음) |

- 대상은 스키마를 DROP한 뒤 다시 만들기 때문에, 제외된 객체는 대상에 남지 않는다.
- **검증:** 소스는 테이블 목록만, 대상은 전체 객체 목록을 조회해 비교한다. 대상에 뷰·루틴·트리거·이벤트가 하나라도 있으면 "대상에만"으로 표시되고 검증이 실패한다.
- **장점:** 계정을 옮기지 않아서 생기던 DEFINER 오류(1449)와, 백업 서버에서 이벤트가 실행될 위험이 없어진다.
- **한계:** 대상 EC2를 복구 원본으로 쓸 때 뷰·루틴·트리거·이벤트 정의는 들어 있지 않다. 필요하면 소스에서 따로 확보해야 한다.

## 6. 대상 스키마명 프리픽스 (`TARGET_SCHEMA_PREFIX`)

`TARGET_SCHEMA_PREFIX="bk_"`이면 소스의 `schema_a1`을 대상에 `bk_schema_a1`로 복구한다. 비워 두면 원래 이름 그대로 복구한다.

- **동작:** `loadDump`의 `schema` 옵션은 스키마 1개씩만 이름을 바꿔 적재할 수 있다. 그래서 프리픽스가 있으면 스키마마다 `includeSchemas:[원본]` + `schema:"프리픽스+원본"`으로 나눠 로드한다(소스당 2번).
- **DROP 대상:** 프리픽스가 붙은 이름(`bk_*`)만 DROP한다. 원래 이름의 스키마가 대상에 있어도 건드리지 않는다.
- **검증:** 소스 스키마명에 프리픽스를 붙여 대상과 비교한다.
- **뷰:** 뷰 정의 안의 자기 스키마 참조(`schema_a1.orders`)는 mysqlsh가 `bk_schema_a1.orders`로 바꿔 준다(mysqlsh 8.4.10에서 확인).
- **확인하지 않은 것:** 다른 스키마를 참조하는 뷰(예: `schema_a1`의 뷰가 `schema_a2`를 참조)와, 루틴·트리거 본문 안에 스키마 이름을 직접 적은 SQL은 바뀌지 않고 원래 이름을 가리킬 수 있다. `DUMP_TABLES_ONLY=true`이면 해당하지 않는다.
- **프리픽스 규칙:** 영문, 숫자, `_`만 쓸 수 있고, 프리픽스를 붙인 이름은 64자 이하여야 한다.
- **프리픽스를 바꾸면:** 이전 이름의 스키마는 대상에 그대로 남는다. 필요 없으면 직접 DROP한다.

## 6-1. 보조 인덱스 없이 적재 (`LOAD_INDEXES`)

`LOAD_INDEXES=false`이면 `loadDump`의 `loadIndexes:false`로 **데이터와 PK만 적재**하고, 미뤄 둔 보조 인덱스는 만들지 않는다.

- **효과:** 로드 후반의 인덱스 생성 단계(테이블 전체 정렬, 정렬 임시 파일, 디스크 큐 급증)가 없어진다. 로드 시간과 디스크 사용량이 보조 인덱스 크기만큼 줄어든다.
- **조건:** `LOAD_DEFER_INDEXES`가 `all`(보조 인덱스 전부 생략) 또는 `fulltext`(FULLTEXT 인덱스만 생략)여야 한다. `off`면 설정 단계에서 실패한다(mysqlsh도 거부).
- **대가:**
  - 대상에서 PK가 아닌 조건으로 조회하면 전체 스캔이 된다. 대상을 조회나 분석에 쓴다면 맞지 않는다.
  - UNIQUE 보조 인덱스도 없어서 중복 검사가 없다.
  - 대상을 복구 원본으로 쓰려면 인덱스를 다시 만들어야 한다. 인덱스 정의는 덤프의 테이블 DDL(`*.sql`)에 있지만 `KEEP_DUMPS=0`이면 성공 후 덤프가 지워진다.
- **검증:** `40_verify.sh`는 테이블 목록만 비교하므로 인덱스가 없어도 통과한다.

## 7. 주의사항

- **일관성:** `consistent:false`이므로 테이블마다 덤프된 시점이 다르다. 운영 중 쓰기가 계속되므로 행 수 비교(`VERIFY_ROWCOUNT`)는 허용 오차(%) 기준으로 판정한다. 이 비교는 reader에서 `COUNT(*)`를 돌리므로 기본값은 off다.
- **DEFINER:** 계정을 옮기지 않으므로 DEFINER가 지정된 뷰/루틴/트리거는 대상에서 실행할 때 `ERROR 1449 (definer does not exist)`가 난다. 로드 자체는 성공한다. 대상에서 실행해야 한다면 아래 중 하나를 고른다.
  1. 대상에 같은 이름의 계정을 잠긴 상태로 만든다 (`CREATE USER 'app'@'%' ACCOUNT LOCK;` + 필요한 권한) — 원본 정의를 그대로 유지
  2. `DUMP_COMPATIBILITY="strip_definers"` — DEFINER를 제거하고 `SQL SECURITY INVOKER`로 바꾼다 (원본과 동작이 달라질 수 있음)
- **이벤트 (`DUMP_TABLES_ONLY=false`일 때):** 소스에서 ENABLED인 이벤트는 대상에도 ENABLED로 만들어진다. 대상의 `event_scheduler`가 ON(8.4 기본값)이면 백업 서버에서 이벤트가 실제로 실행되어 데이터를 바꾼다. 대상에서 `SET PERSIST event_scheduler = OFF;`로 꺼 둔다.
- **소스 읽기 속도 제한 (`DUMP_MAX_RATE`):** 덤프 스레드 1개당 초당 최대 읽기량(mysqlsh `maxRate`)이다. 소스 1대의 최대 읽기량은 대략 `DUMP_MAX_RATE × DUMP_THREADS`다. 예를 들어 `"50M"`에 스레드 2개면 초당 약 100MB다. 단위(`k`, `K`, `M`, `G`)를 반드시 붙인다. 단위 없는 숫자는 바이트로 해석되므로 설정 단계에서 막는다. 소문자 `m`, `g`는 mysqlsh가 거부한다.
- **Aurora reader 부하:** 덤프하는 동안 reader의 CPU/네트워크 사용량이 올라간다. 서비스 트래픽을 받지 않는 reader(custom endpoint에서 제외한 인스턴스)를 쓰는 것이 바람직하다.
- **이후 binlog 복제로 전환할 때:** 복제의 시작점이 되는 덤프는 일관된 시점이어야 한다. 그때는 writer에서 `consistent:true`로 dump(짧은 `LOCK TABLES`)하거나 Aurora clone/snapshot을 써야 하고, 소스 클러스터에 `binlog_format=ROW`, GTID, binlog 보관 시간 설정이 필요하다. 소스가 2대이므로 multi-source replication(채널 2개)으로 구성한다.
