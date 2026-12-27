#!/bin/sh

IS_FIRST_RUN=1

# Пути к файлам
SCRIPT_DIR=$(dirname "$0")
SETTINGS_FILE="settings.txt"
SENT_IDS_FILE="sent_ids.txt"
SENT_IDS_TRIM_ABOVE=500
SENT_IDS_TRIM_TO=300

# Временные файлы
TMP_PAGE_GZ="/tmp/av2notify_$$.page.gz"
TMP_PAGE_HTML="/tmp/av2notify_$$.page.html"
# Разобранные объявления по отдельности, по одному в строке
TMP_ADS_FILE="/tmp/av2notify_$$.ads"
# Время последнего уведомления об ошибке скачивания
ERROR_NOTIFY_FILE="/tmp/av2notify_error_notify"
trap 'rm -f "${TMP_PAGE_GZ}" "${TMP_PAGE_HTML}" "${TMP_ADS_FILE}"' 0

# XPath паттерны
ADS_PATTERN="//div[@data-marker=\"item\" and not(ancestor::div[@data-marker=\"itemsCarousel\"])]"
IDS_PATTERN="string(//div[@data-marker=\"item\"]/@data-item-id)"
TITLES_PATTERN="string(//a[@itemprop=\"url\"]/@title)"
PRICES_PATTERN="string(//meta[@itemprop=\"price\"]/@content)"
PREVIEWS_PATTERN="string((//img[@itemprop=\"image\"])[1]/@srcset)"

# Разбор HTML из stdin
xpath_parse_stream() {
    # xmllint почему-то ломает кодировку у кириллицы, исправляем костылём
    sed '1i\<?xml version="1.0" encoding="UTF-8"?>' | \
    xmllint --noout --html --xpath "$1" - 2>/dev/null;
}

# Разбор HTML-строки объявления: результат в XPATH_VALUE, статус в XPATH_STATUS
xpath_get_value() {
    XPATH_VALUE=$(echo "$1" | xpath_parse_stream "$2")
    XPATH_STATUS=$?
    if [ "${XPATH_STATUS}" -eq 11 ]; then # https://github.com/GNOME/libxml2/blob/master/xmllint.c#L93
        XPATH_STATUS=0
        XPATH_VALUE=""
    fi
    if [ "${XPATH_STATUS}" -ne 0 ]; then
        log "ошибка xmllint (${3}), код ${XPATH_STATUS}"
    fi
    return "${XPATH_STATUS}"
}

# Получение настройки (KEY="value")
get_setting() {
    SETTING_VALUE=$(sed -n "s/^${1}=//p" "${SETTINGS_FILE}" | tail -n 1 | tr -d "\r")
    SETTING_VALUE=${SETTING_VALUE#\"}
    SETTING_VALUE=${SETTING_VALUE%\"}
    printf '%s' "${SETTING_VALUE}"
}

# https://docs.ntfy.sh/publish/
send_ntfy_message() {
    NTFY_TITLE="$1"
    NTFY_MESSAGE="$2"
    NTFY_CLICK="$3"
    NTFY_ATTACH="$4"

    set -- -O /dev/null --timeout=30
    if [ -n "${NTFY_TITLE}" ]; then
        set -- "$@" --header="Title: ${NTFY_TITLE}"
    fi
    if [ -n "${NTFY_CLICK}" ]; then
        set -- "$@" --header="Click: ${NTFY_CLICK}"
    fi
    if [ -n "${NTFY_ATTACH}" ]; then
        set -- "$@" --header="Attach: ${NTFY_ATTACH}"
        set -- "$@" --header="Filename: preview.webp"
    fi
    set -- "$@" --post-data="${NTFY_MESSAGE}" "${NTFY_URL}"

    NTFY_ERR=$(wget "$@" 2>&1)
    NTFY_STATUS=$?
    if [ "${NTFY_STATUS}" -ne 0 ]; then
        # https://www.gnu.org/software/wget/manual/html_node/Exit-Status.html
        NTFY_HTTP_CODE=$(printf '%s\n' "${NTFY_ERR}" | sed -n 's/.*HTTP error \([0-9][0-9]*\).*/\1/p' | tail -n 1)
        NTFY_ERROR_TEXT="wget завершился с кодом ${NTFY_STATUS}"
        if [ -n "${NTFY_HTTP_CODE}" ]; then
            NTFY_ERROR_TEXT="${NTFY_ERROR_TEXT}, HTTP ${NTFY_HTTP_CODE}"
        fi
        log "ошибка отправки в ntfy: ${NTFY_ERROR_TEXT}"
    fi
    return "${NTFY_STATUS}"
}

log() { echo "$(date "+%Y-%m-%d %H:%M:%S") - $*"; }

################################################################################

cd "${SCRIPT_DIR}" || { log "не удалось перейти в ${SCRIPT_DIR}"; exit 1; }

# Проверка доступности xmllint
command -v xmllint >/dev/null 2>&1 || { log "не установлен пакет libxml2-utils"; exit 1; }

# Читаем файл настроек
if [ ! -f "${SETTINGS_FILE}" ]; then
    log "отсутствует файл настроек ${SETTINGS_FILE}"
    exit 1
fi

NTFY_TOPIC=$(get_setting NTFY_TOPIC)
COOKIE=$(get_setting COOKIE)
SEARCH_URL=$(get_setting SEARCH_URL)
USER_AGENT=$(get_setting USER_AGENT)
AVITO_MAX_FETCH_ATTEMPTS=$(get_setting AVITO_MAX_FETCH_ATTEMPTS)
AVITO_FETCH_RETRY_DELAY=$(get_setting AVITO_FETCH_RETRY_DELAY)
AVITO_ERROR_NOTIFY_COOLDOWN=$(get_setting AVITO_ERROR_NOTIFY_COOLDOWN)

# Значения по умолчанию для необязательных настроек
[ -n "${AVITO_MAX_FETCH_ATTEMPTS}" ] || AVITO_MAX_FETCH_ATTEMPTS=5
[ -n "${AVITO_FETCH_RETRY_DELAY}" ] || AVITO_FETCH_RETRY_DELAY=5
[ -n "${AVITO_ERROR_NOTIFY_COOLDOWN}" ] || AVITO_ERROR_NOTIFY_COOLDOWN=3600

# Проверяем, что все данные указаны
if [ -z "${NTFY_TOPIC}" ] || \
    [ -z "${COOKIE}" ] || \
    [ -z "${SEARCH_URL}" ] || \
    [ -z "${USER_AGENT}" ]; then
    log "в ${SETTINGS_FILE} не хватает данных (NTFY_TOPIC, COOKIE, SEARCH_URL или USER_AGENT)"
    exit 1
fi

NTFY_URL="https://ntfy.sh/${NTFY_TOPIC}"

# Скачиваем страницу с выдачей
log "скачиваю "${SEARCH_URL}" с User-Agent: ${USER_AGENT}..."

FETCH_ATTEMPT=1
while [ "${FETCH_ATTEMPT}" -le "${AVITO_MAX_FETCH_ATTEMPTS}" ]; do
    rm -f "${TMP_PAGE_GZ}"
    FETCH_ERR=$(wget -O "${TMP_PAGE_GZ}" --timeout=30 \
              --user-agent="${USER_AGENT}" \
              --header="Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8" \
              --header="Accept-Language: ru-RU,ru;q=0.9" \
              --header="Accept-Encoding: gzip;q=1.0" \
              --header="Cache-Control: no-cache, max-age=0" \
              --header="Cookie: ${COOKIE}" \
              --header="DNT: 1" \
              --header="Pragma: no-cache" \
              --header="Priority: u=0, i" \
              --header="Sec-Fetch-Dest: document" \
              --header="Sec-Fetch-Mode: navigate" \
              --header="Sec-Fetch-Site: none" \
              --header="Sec-Fetch-User: ?1" \
              --header="Upgrade-Insecure-Requests: 1" \
              "${SEARCH_URL}" 2>&1)
    FETCH_STATUS=$?
    if [ "${FETCH_STATUS}" -eq 0 ]; then
        break
    fi

    # https://www.gnu.org/software/wget/manual/html_node/Exit-Status.html
    FETCH_HTTP_CODE=$(printf '%s\n' "${FETCH_ERR}" | sed -n 's/.*HTTP error \([0-9][0-9]*\).*/\1/p' | tail -n 1)
    FETCH_ERROR_TEXT="wget завершился с кодом ${FETCH_STATUS}"
    if [ -n "${FETCH_HTTP_CODE}" ]; then
        FETCH_ERROR_TEXT="${FETCH_ERROR_TEXT}, HTTP ${FETCH_HTTP_CODE}"
    fi

    log "не удалось скачать выдачу (попытка ${FETCH_ATTEMPT} из ${AVITO_MAX_FETCH_ATTEMPTS}): ${FETCH_ERROR_TEXT}"
    if [ "${FETCH_ATTEMPT}" -ge "${AVITO_MAX_FETCH_ATTEMPTS}" ]; then
        FETCH_ERROR_MESSAGE="Не удалось скачать выдачу Авито после ${AVITO_MAX_FETCH_ATTEMPTS} попыток: ${FETCH_ERROR_TEXT}"
        CURRENT_TIME=$(date +%s)
        LAST_ERROR_NOTIFY_TIME=$(cat "${ERROR_NOTIFY_FILE}" 2>/dev/null)
        case "${LAST_ERROR_NOTIFY_TIME}" in
            ""|*[!0-9]*) LAST_ERROR_NOTIFY_TIME=0 ;;
        esac
        if [ $((CURRENT_TIME - LAST_ERROR_NOTIFY_TIME)) -ge "${AVITO_ERROR_NOTIFY_COOLDOWN}" ]; then
            log "отправляю уведомление об ошибке в ntfy..."
            send_ntfy_message "Ошибка av2notify" "${FETCH_ERROR_MESSAGE}"
            NOTIFICATION_STATUS=$?
            if [ "${NOTIFICATION_STATUS}" -eq 0 ]; then
                echo "${CURRENT_TIME}" > "${ERROR_NOTIFY_FILE}"
            else
                log "не удалось отправить уведомление об ошибке в ntfy"
            fi
        else
            log "уведомление об ошибке уже отправлялось недавно, пропускаю"
        fi
        exit 1
    fi

    sleep $((FETCH_ATTEMPT * AVITO_FETCH_RETRY_DELAY))
    FETCH_ATTEMPT=$((FETCH_ATTEMPT + 1))
done

gunzip -c "${TMP_PAGE_GZ}" > "${TMP_PAGE_HTML}"
GUNZIP_STATUS=$?
rm -f "${TMP_PAGE_GZ}"
if [ "${GUNZIP_STATUS}" -ne 0 ]; then
    log "не удалось распаковать ответ Авито: gunzip завершился с кодом ${GUNZIP_STATUS}"
    exit 1
fi

# Проверяем, что ответ не пустой
if [ ! -s "${TMP_PAGE_HTML}" ]; then
    log "пустой ответ от Авито"
    exit 1
fi

# Получаем объявления по отдельности
log "парсинг объявлений..."
tr -d "\n\r" < "${TMP_PAGE_HTML}" | xpath_parse_stream "${ADS_PATTERN}" > "${TMP_ADS_FILE}"
XPATH_STATUS=$?
rm -f "${TMP_PAGE_HTML}"
if [ "${XPATH_STATUS}" -eq 11 ]; then # https://github.com/GNOME/libxml2/blob/master/xmllint.c#L93
    XPATH_STATUS=0
fi
if [ "${XPATH_STATUS}" -ne 0 ]; then
    log "ошибка xmllint (поиск объявлений), код ${XPATH_STATUS}"
    log "не удалось разобрать выдачу, завершаю работу"
    exit 1
fi
if [ ! -s "${TMP_ADS_FILE}" ]; then
    log "объявления не найдены: некорректный url, сменилась разметка или что-то ещё :("
    exit 1
fi

# Проверяем файл с ID отправленных объявлений
if [ -s "${SENT_IDS_FILE}" ]; then
    IS_FIRST_RUN=0

    log "проверяю количество отправленных объявлений в ${SENT_IDS_FILE}..."
    SENT_IDS_COUNT=$(wc -l < "${SENT_IDS_FILE}")
    if [ "${SENT_IDS_COUNT}" -gt "${SENT_IDS_TRIM_ABOVE}" ]; then
        log "отправленных объявлений больше ${SENT_IDS_TRIM_ABOVE}, укорачиваю ${SENT_IDS_FILE} до ${SENT_IDS_TRIM_TO}..."
        sed -i "1,$((SENT_IDS_COUNT - SENT_IDS_TRIM_TO))d" "${SENT_IDS_FILE}"
    fi
else
    IS_FIRST_RUN=1

    log "первый запуск, создаю "${SENT_IDS_FILE}"..."
    touch "${SENT_IDS_FILE}"
fi

# Обработка объявлений
AD_SAVED_COUNT=0
AD_ALREADY_SENT_COUNT=0
AD_ERROR_COUNT=0
while IFS= read -r AD_HTML; do
    xpath_get_value "${AD_HTML}" "${IDS_PATTERN}" "получение ID объявления"
    XPATH_STATUS=$?
    if [ "${XPATH_STATUS}" -ne 0 ]; then
        AD_ERROR_COUNT=$((AD_ERROR_COUNT + 1))
        continue
    fi
    AD_ID="${XPATH_VALUE}"
    if [ -z "${AD_ID}" ]; then
        log "не удалось получить ID объявления, пропускаю..."
        AD_ERROR_COUNT=$((AD_ERROR_COUNT + 1))
        continue
    fi

    # Если первый запуск - просто сохраняем айдишники в sent_ids.txt не отправляя
    if [ "${IS_FIRST_RUN}" -eq 1 ]; then
        echo "${AD_ID}" >> "${SENT_IDS_FILE}"
        AD_SAVED_COUNT=$((AD_SAVED_COUNT + 1))
        continue
    fi

    # Проверяем, отправляли ли уже это объявление
    if grep -qxF "${AD_ID}" "${SENT_IDS_FILE}"; then
        AD_ALREADY_SENT_COUNT=$((AD_ALREADY_SENT_COUNT + 1))
        continue
    fi

    xpath_get_value "${AD_HTML}" "${TITLES_PATTERN}" "получение заголовка"
    XPATH_STATUS=$?
    if [ "${XPATH_STATUS}" -ne 0 ]; then
        AD_ERROR_COUNT=$((AD_ERROR_COUNT + 1))
        continue
    fi
    AD_TITLE="${XPATH_VALUE}"

    xpath_get_value "${AD_HTML}" "${PRICES_PATTERN}" "получение цены"
    XPATH_STATUS=$?
    if [ "${XPATH_STATUS}" -ne 0 ]; then
        AD_ERROR_COUNT=$((AD_ERROR_COUNT + 1))
        continue
    fi
    AD_PRICE="${XPATH_VALUE}"

    xpath_get_value "${AD_HTML}" "${PREVIEWS_PATTERN}" "получение превью"
    XPATH_STATUS=$?
    if [ "${XPATH_STATUS}" -ne 0 ]; then
        AD_ERROR_COUNT=$((AD_ERROR_COUNT + 1))
        continue
    fi
    AD_PREVIEW=$(printf '%s\n' "${XPATH_VALUE}" | sed -n 's/.*\(https[^,]*\) 636w.*/\1/p')

    # Если какие-то значения пусты - пропускаем
    MISSING_AD_FIELDS=""
    if [ -z "${AD_ID}" ]; then
        MISSING_AD_FIELDS="${MISSING_AD_FIELDS} ID"
    fi
    if [ -z "${AD_TITLE}" ]; then
        MISSING_AD_FIELDS="${MISSING_AD_FIELDS} TITLE"
    fi
    if [ -z "${AD_PRICE}" ]; then
        MISSING_AD_FIELDS="${MISSING_AD_FIELDS} PRICE"
    fi
    if [ -n "${MISSING_AD_FIELDS}" ]; then
        log "неполные данные для объявления: пусто${MISSING_AD_FIELDS} (ID='${AD_ID}', TITLE='${AD_TITLE}', PRICE='${AD_PRICE}'), пропускаю..."
        continue
    fi

    # Формируем текст уведомления
    AD_NOTIFICATION_TEXT=$(printf '%s₽\n-----\nhttps://avito.ru/%s' "${AD_PRICE}" "${AD_ID}")

    # Отправляем уведомление
    log "отправляю [https://avito.ru/"${AD_ID}"] - "${AD_TITLE}" за "${AD_PRICE}"Р..."
    send_ntfy_message "${AD_TITLE}" "${AD_NOTIFICATION_TEXT}" "https://avito.ru/${AD_ID}" "${AD_PREVIEW}"
    AD_SEND_STATUS=$?
    if [ "${AD_SEND_STATUS}" -ne 0 ]; then
        log "не удалось отправить объявление ${AD_ID}, попробую в следующий раз"
        AD_ERROR_COUNT=$((AD_ERROR_COUNT + 1))
        continue
    fi

    # Добавляем ID в список отправленных
    echo "${AD_ID}" >> "${SENT_IDS_FILE}"
done < "${TMP_ADS_FILE}"
rm -f "${TMP_ADS_FILE}"

if [ "${IS_FIRST_RUN}" -eq 1 ]; then
    log "первый запуск, сохранено объявлений: ${AD_SAVED_COUNT}"
else
    log "пропущено уже отправленных объявлений: ${AD_ALREADY_SENT_COUNT}"
fi

if [ "${AD_ERROR_COUNT}" -gt 0 ]; then
    log "обработка объявлений завершилась с ошибками: ${AD_ERROR_COUNT}"
    exit 1
fi

# Отправляем сообщение при первом запуске
if [ "$IS_FIRST_RUN" -eq 1 ]; then
    INIT_MESSAGE="Сохранил все объявления с первой страницы (${SEARCH_URL}), жду новых 😇"
    send_ntfy_message "av2notify" "${INIT_MESSAGE}"
    NOTIFICATION_STATUS=$?
    if [ "${NOTIFICATION_STATUS}" -ne 0 ]; then
        log "не удалось отправить приветственное сообщение"
        exit 1
    fi
    log "отправил приветственное сообщение"
fi

log "работа завершена"
