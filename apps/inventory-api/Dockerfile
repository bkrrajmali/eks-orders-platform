# ---- build: compiles and runs unit tests (`docker build --target build .`) ----
FROM maven:3.9-eclipse-temurin-21 AS build
WORKDIR /src
COPY pom.xml .
RUN mvn -B -q dependency:go-offline
COPY src ./src
# CI runs the unit tests in its own stage and passes SKIP_TESTS=true here, so they don't run twice.
ARG SKIP_TESTS=false
RUN mvn -B package -DskipTests=${SKIP_TESTS}

# ---- runtime ----------------------------------------------------------------
FROM eclipse-temurin:21-jre AS runtime
WORKDIR /app

# AWS Distro for OpenTelemetry Java agent: auto-instruments Spring MVC and
# generates X-Ray-compatible trace IDs. Pin a version for reproducible builds.
ARG ADOT_AGENT_URL=https://github.com/aws-observability/aws-otel-java-instrumentation/releases/latest/download/aws-opentelemetry-agent.jar
ADD ${ADOT_AGENT_URL} /opt/aws-opentelemetry-agent.jar
RUN chmod 644 /opt/aws-opentelemetry-agent.jar \
 && useradd --system --uid 10001 app

COPY --from=build /src/target/inventory-api.jar /app/app.jar
USER 10001
ENV JAVA_TOOL_OPTIONS="-javaagent:/opt/aws-opentelemetry-agent.jar -XX:MaxRAMPercentage=75"
EXPOSE 8080
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
