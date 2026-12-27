# av2notify_openwrt

Уведомлялка о новых объявлениях с Авито для OpenWRT. 

Тестировалось на версии `25.12.5, r33051-f5dae5ece4` на роутере [`Xiaomi Mi Router 4`](https://openwrt.org/toh/xiaomi/mi_router_4#info).

## Зависимости

- `xmllint` из пакета `libxml2-utils`

Все остальные утилиты (`grep`, `sed`, `gunzip` и т.д.) - из стандартного `busybox`.  
`uclient-fetch` (компактная замена `wget`) также должен идти из коробки.

## Требования

- ~20-25 Mb свободной RAM (процессы и временные файлы в `/tmp`)
- ~1-1.5 Mb свободной flash памяти (зависимости, файлы скрипта)

## Настройки

1. Установите пакеты:
```sh
$ apk update && apk add libxml2-utils
```

2. Скачайте файлы в отдельную папку, например, `/root/av2notify`:
```sh
$ cd /root && mkdir av2notify && cd av2notify
$ wget -O av2notify.sh https://raw.githubusercontent.com/qzdn/av2notify_openwrt/refs/heads/rewrite-ntfy/av2notify.sh
$ wget -O settings.txt https://raw.githubusercontent.com/qzdn/av2notify_openwrt/refs/heads/rewrite-ntfy/settings.example.txt
```

3. Заполните файл настроек `settings.txt`:
- `NTFY_TOPIC` - тема (topic) на [ntfy.sh](https://ntfy.sh). Придумайте сложное имя, например, `avito_7f3k2m9q`, и подпишитесь на него в приложении ntfy или на сайте `https://ntfy.sh/<topic>`.
- `COOKIE` - Request Header `Cookie`. Получить его можно в `Developer Tools` во вкладке `Network` - обновите страницу с настроенным поиском. В первом запросе в `Request Headers` и будет нужный заголовок.
- `SEARCH_URL` - ссылка на настроенный поиск (с сортировкой `"По дате"`). Желательно не выбирать категории / условия поиска, при которых новые объявления появляются часто (больше 5 в минуту).
- `USER_AGENT` - заголовок `User-Agent` браузера, из которого взяты `COOKIE`. Должен соответствовать этому браузеру.
- `AVITO_MAX_FETCH_ATTEMPTS` - сколько раз пытаться скачать выдачу. Необязательная настройка, по умолчанию `5`.
- `AVITO_FETCH_RETRY_DELAY` - начальная задержка между попытками скачивания в секундах (умножается на номер попытки). Необязательная настройка, по умолчанию `5`.
- `AVITO_ERROR_NOTIFY_COOLDOWN` - минимальный интервал между уведомлениями об ошибке скачивания в секундах. Необязательная настройка, по умолчанию `3600`.

❗ На бесплатном тарифе `ntfy.sh` действует [лимит](https://docs.ntfy.sh/publish/#limitations): 250 сообщений в сутки.

Пример файла `settings.txt`:
```
NTFY_TOPIC="avito_7f3k2m9q"
COOKIE="srv_id=...; location=...; ...; ft="..."; ..."
SEARCH_URL="https://www.avito.ru/moskva/telefony/mobile-ASgBAgICAUSwwQ2..."
USER_AGENT="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36"
```

4. Выдайте права на запуск:
```sh 
$ chmod +x av2notify.sh
```

5. [Добавьте задачу](https://openwrt.org/docs/guide-user/base-system/cron) в `crontab` c периодом около 10-15 минут:
```sh
$ crontab -e
```
```
*/10 * * * * /root/av2notify/av2notify.sh
```
или
```
# Удаляем логи перед 00:00 и 12:00
59 11,23 * * * rm /var/log/av2notify.log

# Запускаем скрипт каждые 10 минут с выводом логов и со случайной задержкой до минуты, с 07:00 до 01:00
*/10 0,7-23 * * * sleep $(( $RANDOM % 60 + 1 )) && /root/av2notify/av2notify.sh >> /var/log/av2notify.log 2>&1

# ... каждые 30 минут ..., с 01:00 до 07:00
*/30 1-6 * * * sleep $(( $RANDOM % 60 + 1 )) && /root/av2notify/av2notify.sh >> /var/log/av2notify.log 2>&1
```

