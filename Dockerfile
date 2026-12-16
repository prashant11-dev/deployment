# 1. Start from the JDK 21 image (has Java installed)
FROM eclipse-temurin:21-jre

# 2. Folder inside the container where our app will live
WORKDIR /app

# 3. Copy the jar from your Mac (target/) into the container
COPY target/deployment.jar app.jar

# 4. The app listens on port 8080
EXPOSE 8080


# 5. Command that runs when the container starts
ENTRYPOINT ["java", "-jar", "app.jar"]
