FROM mirror.gcr.io/library/ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl unzip openjdk-17-jre-headless xvfb xdotool imagemagick procps \
      libwebkit2gtk-4.1-0 libgtk-3-0t64 libusb-1.0-0 libsm6 libxxf86vm1 libsecret-1-0 libgl1 \
 && rm -rf /var/lib/apt/lists/*
RUN curl -sSf -o /tmp/sdk.zip https://developer.garmin.com/downloads/connect-iq/sdks/connectiq-sdk-lin-9.3.1-2026-12-07-7ab200325.zip \
 && mkdir /sdk && unzip -q /tmp/sdk.zip -d /sdk && rm /tmp/sdk.zip && chmod +x /sdk/bin/* && mkdir -p /root/.Garmin/ConnectIQ/Devices /root/.Garmin/ConnectIQ/Fonts
ENV PATH=/sdk/bin:$PATH DISPLAY=:99
CMD ["sleep","infinity"]
