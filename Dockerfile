FROM debian:trixie-slim

ARG APP_UID=1000
ENV DEBIAN_FRONTEND=noninteractive

# 1. Pakete aus packages.txt (eine Zeile pro Paket, # = Kommentar)
COPY packages.txt /tmp/packages.txt
RUN apt-get update \
 && grep -vE '^\s*(#|$)' /tmp/packages.txt | xargs -r apt-get install -y --no-install-recommends \
 && rm -rf /var/lib/apt/lists/* /tmp/packages.txt

# 2. Zusätzliche Installationen (CPAN, npm, Downloads ...) -> install.sh
COPY install.sh /tmp/install.sh
RUN bash /tmp/install.sh && rm -f /tmp/install.sh

# 3. Unprivilegierter Laufzeit-User
RUN useradd -m -u "${APP_UID}" -s /bin/bash app
USER app
WORKDIR /data

# Eigene Anwendung hier eintragen
CMD ["sleep", "infinity"]
