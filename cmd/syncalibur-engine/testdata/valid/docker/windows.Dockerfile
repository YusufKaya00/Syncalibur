# escape=`
FROM mcr.microsoft.com/windows/nanoserver:ltsc2022
RUN dir C:\ && `
    echo it`s
COPY a C:\
CMD ["cmd"]
