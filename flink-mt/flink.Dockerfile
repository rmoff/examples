FROM apache/flink:2.2-java21
SHELL ["/bin/bash", "-c"]

USER root

# Install some useful tools
RUN apt-get update && \
    apt-get install -y neovim tree lnav unzip

RUN echo "Purge apt artifacts" && \
    apt-get purge -y --auto-remove $build_deps && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

USER flink

WORKDIR /opt/flink

RUN curl -fsSL https://repo1.maven.org/maven2/org/apache/flink/flink-table-filesystem-test-utils/2.2.0/flink-table-filesystem-test-utils-2.2.0.jar \
    -o /opt/flink/lib/flink-table-filesystem-test-utils-2.2.0.jar && \
    curl -fsSL https://repo1.maven.org/maven2/org/apache/flink/flink-sql-connector-kafka/4.0.1-2.0/flink-sql-connector-kafka-4.0.1-2.0.jar \
    -o /opt/flink/lib/flink-sql-connector-kafka-4.0.1-2.0.jar

# Set the launch command
CMD ./bin/start-cluster.sh && sleep infinity
