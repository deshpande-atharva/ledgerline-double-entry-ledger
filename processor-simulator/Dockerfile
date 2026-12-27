# syntax=docker/dockerfile:1
# Build context: the repository root (docker build -f processor-simulator/Dockerfile .).

FROM eclipse-temurin:21-jdk-noble@sha256:94b1944cddd1829ecf6adec6f7b0dd9eb8727320d91309cf053ee9429baf5630 AS build
WORKDIR /workspace
COPY gradlew settings.gradle.kts build.gradle.kts gradle.properties ./
COPY gradle gradle
COPY buildSrc buildSrc
COPY ledger-service/build.gradle.kts ledger-service/
COPY processor-simulator/build.gradle.kts processor-simulator/
RUN --mount=type=cache,target=/root/.gradle \
    ./gradlew --no-daemon --no-configuration-cache -q :processor-simulator:dependencies > /dev/null
COPY processor-simulator/src processor-simulator/src
RUN --mount=type=cache,target=/root/.gradle \
    ./gradlew --no-daemon --no-configuration-cache :processor-simulator:bootJar \
    && cp processor-simulator/build/libs/processor-simulator-*[!n].jar /workspace/application.jar \
    && java -Djarmode=tools -jar /workspace/application.jar extract --layers --launcher \
        --destination /workspace/extracted

FROM eclipse-temurin:21-jre-noble@sha256:24993b031606539deb2743c4623a63285995177fcabbf8f99378a241dddab5f7
RUN groupadd --system --gid 10001 simulator \
    && useradd --system --uid 10001 --gid simulator --no-create-home --home-dir /nonexistent \
        --shell /usr/sbin/nologin simulator
WORKDIR /app
COPY --from=build /workspace/extracted/dependencies/ ./
COPY --from=build /workspace/extracted/spring-boot-loader/ ./
COPY --from=build /workspace/extracted/snapshot-dependencies/ ./
COPY --from=build /workspace/extracted/application/ ./
USER 10001:10001
ENV JAVA_TOOL_OPTIONS="-XX:InitialRAMPercentage=25 -XX:MaxRAMPercentage=70 -XX:+ExitOnOutOfMemoryError -Djava.io.tmpdir=/tmp"
EXPOSE 8090 8091
HEALTHCHECK --interval=10s --timeout=5s --start-period=30s --retries=6 \
    CMD curl -fsS http://127.0.0.1:8091/admin/stats > /dev/null || exit 1
ENTRYPOINT ["java", "org.springframework.boot.loader.launch.JarLauncher"]
