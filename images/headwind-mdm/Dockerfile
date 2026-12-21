# syntax=docker/dockerfile:1.7
# PRD-196 : Headwind MDM Community Edition, construit depuis le code source public épinglé.
# L'image publiée par l'éditeur (headwindmdm/hmdm) télécharge un WAR non épinglé au démarrage et
# précède le correctif d'autorisation de la 5.41.4 : elle n'est pas utilisée.
# Mise à jour : changer HMDM_COMMIT (commit du tag amont), IMAGE_VERSION et les digests, puis
# relire les notes amont et le diff des filtres REST avant le merge.
FROM maven:3.9-eclipse-temurin-11@sha256:7bb84a451705605a47d24eb844d4d9ab03e33e131a507db76aafe25db3907f64 AS build
ARG HMDM_COMMIT=dfe9fdb5d7eff2335b192b0709cb95ad7ab557f1
RUN apt-get update && apt-get install -y --no-install-recommends git && apt-get clean && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home builder && mkdir /src && chown builder /src
USER builder
WORKDIR /src
RUN git init -q . \
    && git fetch -q --depth 1 https://github.com/h-mdm/hmdm-server.git "$HMDM_COMMIT" \
    && git checkout -q FETCH_HEAD \
    && cp server/build.properties.example server/build.properties \
    && mvn -B -ntp -DskipTests package \
    && mkdir /tmp/webapp && cd /tmp/webapp && jar xf /src/server/target/launcher.war

FROM tomcat:10.1-jdk11-temurin-noble@sha256:02ee42664c481220892e452eb3d82f5e5d59c43c71aa60a40ebd0a0d6769bd1d
ARG IMAGE_VERSION=5.41.4
# aapt lit le nom de paquet et la version des APK déposés dans la console.
RUN apt-get update && apt-get install -y --no-install-recommends aapt curl \
    && apt-get clean && rm -rf /var/lib/apt/lists/* \
    && sed -i 's/<Server port="8005"/<Server port="-1"/' /usr/local/tomcat/conf/server.xml
COPY --from=build /tmp/webapp /usr/local/tomcat/webapps/ROOT
COPY --from=build /src/install/sql/hmdm_init.en.sql /src/install/emails /opt/hmdm/
COPY context.xml entrypoint.sh ready.sh /opt/hmdm/
RUN chmod 0755 /opt/hmdm/entrypoint.sh /opt/hmdm/ready.sh
LABEL org.opencontainers.image.source="https://github.com/SmadjaPaul/kube-ops" \
      org.opencontainers.image.version="${IMAGE_VERSION}"
USER 1000:1000
EXPOSE 8080
ENTRYPOINT ["/opt/hmdm/entrypoint.sh"]
