# server-infra

서버 한 대에서 여러 서비스를 Docker Compose로 운영하는 설정의 공개용 사본입니다. Nginx 리버스 프록시 하나가 HTTPS를 종료하고, 서비스별 compose 프로젝트로 요청을 넘깁니다.

> 비밀값은 모두 `${...}` 환경변수 참조로 바꿨고, 도메인은 `service-a.example.com` 형태로 바꿨습니다. 운영 서버의 프록시에는 도메인별 설정 파일이 14개 있으며, 여기에는 패턴이 다른 대표 2개와 서비스 compose 2개만 담았습니다.

## 구조

```mermaid
flowchart LR
    user([인터넷]) -->|80 / 443| nginx

    subgraph proxy["proxy 프로젝트 (proxy/)"]
        nginx[nginx<br/>HTTPS 종료]
        certbot[certbot<br/>인증서 갱신]
        certbot -. 인증서 볼륨 공유 .-> nginx
    end

    subgraph s2["skhuthon-timetable"]
        sb[springboot] --> db2[(MySQL 8.0)]
        sb --> ai[fastapi]
    end
    subgraph s3["gdgcheckin"]
        gc[gdg-checkin-app] --> db3[(MySQL 8.0)]
    end

    nginx --> sb
    nginx --> gc
```

프록시와 서비스는 서로 다른 compose 프로젝트이고, 외부 네트워크 `docker_app-network` 하나로만 연결됩니다. DB는 서비스별 내부 네트워크에 두어 프록시가 직접 접근하지 못합니다(gdgcheckin).

## DB 접근 제한

- 모든 DB의 호스트 포트는 `127.0.0.1`에만 바인딩합니다(`127.0.0.1:3306:3306` 형태). 외부에서 열려 있는 포트는 nginx의 80/443뿐입니다.
- 앱은 호스트 포트가 아니라 Docker 네트워크 안의 서비스 이름(`db`, `gdg-checkin-mysql` 등)으로 DB에 접속하므로, 바인딩을 제한해도 서비스 동작에는 영향이 없습니다.
- Docker가 공개한 포트는 호스트 방화벽(ufw) 규칙을 거치지 않을 수 있어서, 방화벽에 의존하지 않고 바인딩 주소 자체를 제한했습니다.
- 관리 도구(MySQL Workbench 등)는 SSH 터널로 접속합니다. 예: `ssh -L 3308:127.0.0.1:3308 <user>@<server>` 후 로컬 `127.0.0.1:3308`로 접속.

## 프록시를 독립 compose로 분리한 이유

2026-10-25 이전에는 nginx와 certbot이 한 서비스의 compose 파일 안에 함께 정의되어 있었습니다. 그 프로젝트를 내리거나 다시 올리면 모든 도메인의 진입점이 함께 내려갔습니다.

분리 후 설정에서 확인되는 것은 다음과 같습니다.

- **재배포 범위가 서비스 하나로 줄어듭니다.** `proxy/docker-compose.yml`은 `name: proxy`인 별도 프로젝트이고, 서비스 compose는 `docker_app-network`를 `external: true`로 참조만 합니다. 서비스 프로젝트를 `down`/`up` 해도 nginx 컨테이너와 네트워크는 그대로 남습니다.
- **서비스가 꺼져 있어도 nginx가 기동됩니다.** `proxy_pass`에 호스트 이름을 직접 쓰면 nginx는 시작할 때 이름을 찾지 못하면 종료합니다. 그래서 `conf.d/00-resolver.conf`에서 Docker 내장 DNS(`127.0.0.11`, `valid=10s`)를 지정하고, `set $target http://컨테이너:포트; proxy_pass $target;` 형태로 요청 시점에 이름을 찾게 했습니다(`service-a`). `upstream` 블록을 쓰는 곳은 `zone` + `server ... resolve`로 같은 효과를 냅니다(`service-b`).
- **재배포로 컨테이너 IP가 바뀌어도 nginx를 재시작하지 않습니다.** 위 resolver 설정으로 10초 안에 새 주소를 다시 조회합니다.

## HTTPS 인증서 발급과 갱신

- **발급**: Let's Encrypt webroot 방식입니다. 각 도메인의 80번 server 블록이 `/.well-known/acme-challenge/`를 `/var/www/certbot`에서 서빙하고, 그 밖의 요청은 HTTPS로 301 리다이렉트합니다. 새 도메인은 `docker compose run --rm certbot certonly --webroot -w /var/www/certbot -d <도메인>`으로 발급합니다.
- **갱신**: certbot 컨테이너가 12시간마다 `certbot renew`를 실행합니다.
- **반영**: nginx 컨테이너가 6시간마다 `nginx -s reload`를 실행해 갱신된 인증서를 읽습니다.
- nginx와 certbot은 `./certbot/conf`, `./certbot/www` 두 볼륨을 공유합니다. 이 폴더는 저장소에 포함하지 않습니다.

## DB 백업

대상은 운영 중인 MySQL 컨테이너입니다(`backup/backup-mysql.sh`, `backup/crontab.txt`).

- **주기**: cron으로 매일 03:30에 실행합니다.
- **방식**: `docker exec`로 DB 컨테이너 안에서 `mysqldump --all-databases --single-transaction --routines --triggers --events`를 실행하고 gzip으로 압축합니다.
- **비밀번호**: 컨테이너에 이미 있는 `MYSQL_ROOT_PASSWORD`를 컨테이너 안에서 읽습니다. 호스트의 명령줄이나 스크립트에 비밀번호가 남지 않습니다.
- **검증**: `.partial` 파일에 먼저 쓰고 `gunzip -t`로 압축을 검사한 뒤 최종 이름으로 바꿉니다. 중간에 실패한 덤프는 백업으로 남지 않습니다.
- **보관**: 호스트의 `~/backups/mysql/`에 `mysql-YYYYMMDD-HHMM.sql.gz`로 저장하고, 7일이 지난 파일은 삭제합니다. `umask 077`로 소유자만 읽을 수 있습니다.

## 폴더 구조

```
proxy/
  docker-compose.yml         nginx + certbot (독립 프로젝트)
  conf.d/
    00-resolver.conf         Docker 내장 DNS 지정
    service-a.example.com.conf   기본형: 80 → 301, 443 → 컨테이너
    service-b.example.com.conf   upstream + resolve 형태
services/
  skhuthon-timetable/        시간표 추천: Spring Boot + FastAPI(추천) + MySQL, DB 포트는 127.0.0.1만
  gdgcheckin/                앱 + MySQL, 내부 네트워크 분리, healthcheck, DB 포트는 127.0.0.1만
backup/
  backup-mysql.sh            DB 덤프 스크립트
  crontab.txt                등록된 cron 줄
```

각 폴더의 `.env.example`에는 필요한 환경변수 이름만 있습니다. 나머지 도메인의 server 블록은 `service-a`와 같은 패턴이라 생략했습니다.
