# Build context: the L2JLisvus submodule (sources/lisvus). Extra context "scripts" = servers/lisvus.

FROM eclipse-temurin:25-jdk AS build

ARG ANT_VERSION=1.10.15
ARG ANT_SHA512=d78427aff207592c024ff1552dc04f7b57065a195c42d398fcffe7a0145e8d00cd46786f5aa52e77ab0fdf81334f065eb8011eecd2b48f7228e97ff4cb20d16c

# Ant from Apache instead of apt: the distro package pulls in an older JDK.
ADD https://archive.apache.org/dist/ant/binaries/apache-ant-${ANT_VERSION}-bin.tar.gz /tmp/ant.tar.gz
RUN echo "${ANT_SHA512}  /tmp/ant.tar.gz" | sha512sum -c - \
	&& tar -xzf /tmp/ant.tar.gz -C /opt \
	&& ln -s "/opt/apache-ant-${ANT_VERSION}/bin/ant" /usr/local/bin/ant \
	&& rm /tmp/ant.tar.gz

# The core build produces login/ and gameserver/ (jar, libs, configs); the datapack build adds data/.
# Both are merged into /opt/l2/dist/{login,game}, the layout entrypoint.sh expects. The builds call
# "git describe" for the version tag; without git in the image the tag stays empty.
WORKDIR /src
COPY . .
RUN ant -f core/build.xml dist \
	&& ant -f datapack/build.xml export \
	&& mkdir -p /opt/l2/dist \
	&& cp -r core/build/dist/login /opt/l2/dist/login \
	&& cp -r core/build/dist/gameserver /opt/l2/dist/game \
	&& cp -r datapack/build/dist/gameserver/. /opt/l2/dist/game/ \
	&& cp -r datapack/build/dist/login/. /opt/l2/dist/login/

FROM eclipse-temurin:25-jre

COPY --from=build /opt/l2/dist /opt/l2/dist
COPY --from=scripts entrypoint.sh /usr/local/bin/entrypoint.sh
# Guard against CRLF line endings from a Windows checkout
RUN sed -i 's/\r$//' /usr/local/bin/entrypoint.sh && chmod +x /usr/local/bin/entrypoint.sh

WORKDIR /opt/l2/dist
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
