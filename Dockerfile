# syntax=docker/dockerfile:1

FROM mcr.microsoft.com/dotnet/sdk:10.0.405@sha256:20ea3ff66cb468380b277c332b64cf816a385e44179a11f43fbd9385de4b0f60 AS build
ARG BUILD_CONFIGURATION=Release
WORKDIR /src

COPY ["global.json", "./"]
COPY ["Directory.Build.props", "./"]
COPY ["Directory.Packages.props", "./"]
COPY ["src/ReferenceApplication.Infrastructure/ReferenceApplication.Infrastructure.csproj", "src/ReferenceApplication.Infrastructure/"]
COPY ["src/ReferenceApplication.Infrastructure/packages.lock.json", "src/ReferenceApplication.Infrastructure/"]
COPY ["src/ReferenceApplication.Web/ReferenceApplication.Web.csproj", "src/ReferenceApplication.Web/"]
COPY ["src/ReferenceApplication.Web/packages.lock.json", "src/ReferenceApplication.Web/"]

RUN dotnet restore "src/ReferenceApplication.Web/ReferenceApplication.Web.csproj" --locked-mode

COPY . .

RUN dotnet publish "src/ReferenceApplication.Web/ReferenceApplication.Web.csproj" \
    --configuration $BUILD_CONFIGURATION \
    --output /app/publish \
    --no-restore \
    /p:UseAppHost=false \
    /p:ContinuousIntegrationBuild=true

# Package the checked-in EF Core migrations as a self-contained executable. The pinned dotnet-ef version comes from the
# repository tool manifest, and --no-build reuses the Release output produced by publish above.
FROM build AS migrations-build
RUN dotnet tool restore \
    && dotnet tool run dotnet-ef migrations bundle \
        --project src/ReferenceApplication.Infrastructure \
        --startup-project src/ReferenceApplication.Web \
        --context ApplicationDbContext \
        --configuration $BUILD_CONFIGURATION \
        --no-build \
        --output /app/efbundle

# Opt-in, one-shot image that applies migrations to the configured ApplicationDatabase and exits. The application never
# migrates at startup; Docker Compose runs this image before the web service. Build it with --target migrations.
FROM mcr.microsoft.com/dotnet/aspnet:10.0@sha256:482bca7e7729e4a3231f67968b91a9ae167943e8d9f1c9b3e8f4ec0216c3afeb AS migrations
WORKDIR /app

ENV DOTNET_RUNNING_IN_CONTAINER=true

# The bundle builds the application's own host to resolve ApplicationDbContext, so it reads the same appsettings and
# environment variables as the web service.
COPY --from=build /app/publish .
COPY --from=migrations-build /app/efbundle ./efbundle

RUN mkdir -p /app/Logs /app/data && chown -R $APP_UID:$APP_UID /app

USER $APP_UID

ENTRYPOINT ["./efbundle"]

# The runtime image stays last so a plain `docker build .` produces it.
FROM mcr.microsoft.com/dotnet/aspnet:10.0-azurelinux3.0@sha256:1d1cc18e4952d44d45a89efb21b4f70bc8a1a9b64eccea575dcf5c1b2c99b2ea AS final

# The pinned Microsoft image predates these Azure Linux security builds. Keep the versions exact so x64 and ARM64
# builds receive the reviewed fixes without an unbounded distribution upgrade; remove this layer after a pinned base
# image refresh includes the same or newer packages.
RUN tdnf --refresh install -y \
        expat-2.10.0-3.azl3 \
        expat-libs-2.10.0-3.azl3 \
        icu-72.1.0.3-3.azl3 \
        krb5-1.21.3-9.azl3 \
        libpcre2-16-0-10.49-1.azl3 \
        libpcre2-32-0-10.49-1.azl3 \
        libpcre2-8-0-10.49-1.azl3 \
        libpcre2-posix2-10.49-1.azl3 \
        pcre2-10.49-1.azl3 \
        pcre2-tools-10.49-1.azl3 \
        zstd-libs-1.5.5-3.azl3 \
    && tdnf clean all

WORKDIR /app

ENV ASPNETCORE_URLS=http://+:8080 \
    DOTNET_RUNNING_IN_CONTAINER=true

EXPOSE 8080

COPY --from=build /app/publish .

RUN mkdir -p /app/Logs /app/data /app/data-protection-keys && chown -R $APP_UID:$APP_UID /app

USER $APP_UID

# Health probing is delegated to Docker Compose, Kubernetes, load balancers,
# or hosting infrastructure. Use /health/live and /health/ready.
HEALTHCHECK NONE

ENTRYPOINT ["dotnet", "ReferenceApplication.Web.dll"]
